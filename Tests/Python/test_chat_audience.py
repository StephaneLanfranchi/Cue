"""Regression coverage for recipient isolation and queued replies in a single thread."""
from localization import tr
from pathlib import Path
from contextlib import closing
import io
import json
from tempfile import TemporaryDirectory
import sqlite3
import unittest
from unittest.mock import patch

import mailbox_relay as relay


def mailbox(test_case, path, *projects):
    relay.mail_store.initialize(path)
    db = sqlite3.connect(path, isolation_level=None)
    test_case.addCleanup(db.close)
    for project in projects:
        relay.mail_store.register(db, project, relay.PROGRAMS)
    return db


class ChatAudienceTests(unittest.TestCase):
    def setUp(self):
        folder = TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.enterContext(patch.object(relay, "ROOT", Path(folder.name)))
        self.db = mailbox(self, Path(folder.name) / "mail.sqlite", "/project")

    def mail(self, sender, mode, text, recipients, parent=None):
        options = {"parent": parent} if parent is not None else {
            "thread": "thread", "topic": "mac-chat-" + mode, "subject": "Relecture"}
        return relay.publish_mail(self.db, "/project", sender, recipients, text, **options)

    def assert_reply(self, parent, sender, recipients, body):
        replies = self.db.execute("""SELECT m.id,m.body_md FROM messages m JOIN agents a ON a.id=m.sender_id
            WHERE json_extract(m.archive_metadata_json,'$.reply_to')=? AND a.name=?""",
            (parent, sender)).fetchall()
        self.assertEqual(len(replies), 1)
        number, text = replies[0]
        self.assertEqual(text, body)
        rows = self.db.execute("""SELECT a.name FROM message_recipients r JOIN agents a ON a.id=r.agent_id
            WHERE r.message_id=? AND r.kind='to'""", (number,))
        self.assertCountEqual([row[0] for row in rows], recipients)
        return number

    def test_notifications_only_interrupt_for_user_facing_results(self):
        user, claude, codex = relay.USER, relay.CLAUDE, relay.CODEX
        with TemporaryDirectory() as folder, patch.object(relay, "ROOT", Path(folder)), \
                patch.object(relay, "NOTIFIED", Path(folder) / "cursor"), patch.object(relay, "run") as send:
            relay.save(0, relay.NOTIFIED)
            request = self.mail(user, "consult-codex", "Demande", [codex])
            first = self.mail(codex, "", "Préparation", [user, claude], request)
            second = self.mail(claude, "", "Vérification", [user, codex], first)
            final = self.mail(codex, "", "Synthèse", [user, claude], second)
            self.mail(claude, "", "Interne", [codex], final)
            ticket = "f" * 32
            group = self.mail(user, "group-12--" + ticket, "Travail groupé", [claude, codex])
            relay.save({"prerequisites": {"Codex": ["Claude Code"]}}, relay.ROOT / f"send-{ticket}.json")
            self.mail(claude, "", "Contribution", [user], group)
            synthesis = self.mail(codex, "", "Synthèse", [user], group)
            relay.publish_notifications(self.db)
            relay.publish_notifications(self.db)
            self.assertEqual([int(call.args[0][2]) for call in send.call_args_list], [final, synthesis])
            self.assertEqual(json.loads(send.call_args.args[1])["thread"], "thread")

    def test_question_delivery_retries_and_deduplicates_distinct_turns(self):
        with TemporaryDirectory() as folder, patch.object(relay, "ROOT", Path(folder)), patch.object(relay, "run") as send:
            request = self.mail(relay.USER, "codex", "Demande", [relay.CODEX])
            runtime = sqlite3.connect(relay.ROOT / "runtime.sqlite3")
            self.addCleanup(runtime.close)
            runtime.executescript("""CREATE TABLE turns(id,request_id,agent,status);
                CREATE TABLE chat_questions(turn_id,response,created);""")
            for turn in ("a", "b"):
                runtime.execute("INSERT INTO turns VALUES(?,?,'Codex','blocked')", (turn, request))
                runtime.execute("INSERT INTO chat_questions VALUES(?,NULL,0)", (turn,))
            runtime.commit()
            send.side_effect = ["submitted", RuntimeError("unavailable")]
            with self.assertRaises(RuntimeError): relay.publish_questions(self.db)
            send.side_effect = None
            relay.publish_questions(self.db)
            relay.publish_questions(self.db)
            self.assertEqual([json.loads(call.args[1])["turn"] for call in send.call_args_list], ["a","b","b"])
            runtime.execute("UPDATE chat_questions SET response='ok'")
            runtime.commit()
            relay.publish_questions(self.db)
            self.assertEqual(json.loads((relay.ROOT / "notified-questions.json").read_text()), [])

    def test_history_scoped_before_sending(self):
        user, claude, codex = relay.USER, relay.CLAUDE, relay.CODEX
        c = self.mail(user, "address-claude--old", "Claude privé", [claude])
        x = self.mail(user, "codex", "Codex privé", [codex])
        self.mail(claude, "address-claude--old", "Ancienne copie automatique", [user,codex], c)
        both = self.mail(user, "consult-codex", "Question commune", [codex])
        current = self.mail(user, "address-codex", "Question en attente", [codex])
        self.mail(codex, "codex", "Réponse privée tardive", [user], x)
        self.mail(codex, "consult-codex", "Réponse partagée tardive", [claude,user], both)
        shared = {"Question commune", "Réponse partagée tardive"}
        for agents, expected in [([claude,codex], shared), ([claude], shared | {"Claude privé", "Ancienne copie automatique"}),
                                 ([codex], shared | {"Codex privé", "Réponse privée tardive"})]:
            rows = relay.chat_history(self.db, "/project", "thread", current, agents)
            self.assertEqual({row[1] for row in rows}, expected)

    def test_direct_agents_do_not_share_history(self):
        for agent, name in relay.NAMES.items():
            mode = next(key for key, ids in relay.MODES.items() if key.startswith("address-") and ids == [agent])
            number = self.mail(relay.USER, mode, f"Question {name}", [agent])
            self.mail(agent, mode, f"Réponse {name}", [relay.USER], number)
        number = self.mail(relay.USER, "consult-codex", "Question commune", [relay.CODEX])
        for agent, name in relay.NAMES.items():
            rows = relay.chat_history(self.db, "/project", "thread", number, [agent])
            self.assertEqual({row[1] for row in rows}, {f"Question {name}", f"Réponse {name}"})

    def test_consultation_sees_only_shared_inputs(self):
        user, claude, codex = relay.USER, relay.CLAUDE, relay.CODEX
        self.mail(user, "address-claude", "PRIVATE_TOKEN", [claude])
        instruction = "Claude relève les acceptations du lot A. Codex vérifie les rejets et l’étiquette du lot B."
        number = self.mail(user, "consult-claude", instruction, [claude])

        with patch.object(relay, "ask", side_effect=["Vérifie les rejets du lot A.", "Avis", "Synthèse"]) as ask, \
             patch.object(relay, "notify"), patch.object(relay, "save"):
            relay.handle_chat(self.db, {"cursor": number-1}, None, Path("/project"), {})
            self.assertEqual([c.args[0] for c in ask.call_args_list], [claude,codex,claude])
            self.assertTrue(all("PRIVATE_TOKEN" not in c.args[1] for c in ask.call_args_list))
            for call in ask.call_args_list:
                self.assertTrue(call.args[1].endswith(instruction))
            self.assertIn("Vérifie les rejets du lot A.", ask.call_args_list[1].args[1])
            self.assertIn(tr("Verify your part against the requested source. If the other agent’s question changes the scope, identify the difference and answer the original request."), ask.call_args_list[1].args[1])
            self.assertIn("Avis", ask.call_args.args[1])

        first = self.assert_reply(number, claude, [user, codex], "Vérifie les rejets du lot A.")
        second = self.assert_reply(first, codex, [user, claude], "Avis")
        self.assert_reply(second, claude, [user, codex], "Synthèse")
        read = self.db.execute("""SELECT r.message_id,a.name FROM message_recipients r JOIN agents a ON a.id=r.agent_id
            WHERE r.read_ts IS NOT NULL""")
        self.assertCountEqual(list(read), [(number, claude), (first, codex), (second, claude)])

    def test_same_submission_retried_after_publication_is_delivered_once(self):
        with TemporaryDirectory() as tmp, patch.object(relay, "ROOT", Path(tmp)):
            payload = dict(project=tmp, thread="thread", mode="address-codex", body="Check", models="{}")
            for number in [1, 1, 2]:
                payload["submission"] = f"{number:032x}"
                with patch.object(relay.sys, "stdin", io.StringIO(json.dumps(payload))):
                    relay.app_command(self.db, "--send-chat")
            self.assertEqual(self.db.execute("SELECT COUNT(*) FROM messages").fetchone()[0], 2)
            self.assertEqual(self.db.execute("SELECT COUNT(*) FROM message_recipients").fetchone()[0], 2)
            self.assertEqual(len(list(Path(tmp).glob("send-*.json"))), 2)

    def test_send_preserves_leading_options_in_subject_and_body(self):
        with TemporaryDirectory() as tmp:
            body = "--json\n- observation = 1"
            payload = dict(project=tmp, thread="thread", mode="address-codex", body=body)
            with patch.object(relay.sys, "stdin", io.StringIO(json.dumps(payload))), \
                 patch.object(relay, "ROOT", Path(tmp)):
                relay.app_command(self.db, "--send-chat")
            self.assertEqual(self.db.execute("SELECT subject,body_md FROM messages").fetchall(),
                             [("--json - observation = 1", body)])

    def test_duo_routes_both_turns_in_the_selected_order(self):
        for mode, first, second in [("duo", relay.CLAUDE, relay.CODEX), ("duo-codex", relay.CODEX, relay.CLAUDE)]:
            with self.subTest(mode=mode):
                number = self.mail(relay.USER, mode, "Relisez", [first])
                with patch.object(relay, "ask", side_effect=["Première réponse", "Complément"]) as ask, \
                     patch.object(relay, "notify"), patch.object(relay, "save"):
                    relay.handle_chat(self.db, {"cursor": number - 1}, None, Path("/project"), {})
                self.assertEqual([call.args[0] for call in ask.call_args_list], [first, second])
                self.assertIn("Première réponse", ask.call_args.args[1])
                reply = self.assert_reply(number, first, [relay.USER], "Première réponse")
                self.assert_reply(reply, second, [relay.USER, first], "Complément")

    def test_legacy_consultation_retries_only_the_saved_peer_reply(self):
        user, claude, codex = relay.USER, relay.CLAUDE, relay.CODEX
        mode = "consult-claude"
        request = self.mail(user, mode, "Vérifie les rejets", [claude])
        question = self.mail(claude, mode, "Combien de rejets ?", [user, codex], request)
        draft = "- Lot B = 1\n- Étiquette Iris-42"
        legacy = {"cursor": request - 1, "target": request, "scoped_draft_for": question,
                  "draft": draft, "failures": 4, "retry_after": 0, "models": {},
                  "error": "am exited 2 (see account or service status)"}
        with TemporaryDirectory() as tmp, patch.object(relay, "ROOT", Path(tmp)), \
             patch.object(relay, "notify"), \
             patch.object(relay, "ask", return_value="Synthèse") as ask:
            path = Path(tmp) / "project-1.chat.waiting-1.json"
            path.write_text(json.dumps(legacy))
            relay.process(self.db, path, {}, relay.handle_chat, Path("/project"), {})
            ask.assert_called_once()
            self.assertEqual(ask.call_args.args[0], claude)
            self.assertIn(draft, ask.call_args.args[1])
            self.assertFalse(path.exists())
            bodies = [row[0] for row in self.db.execute("SELECT body_md FROM messages ORDER BY id")]
            self.assertEqual(bodies, ["Vérifie les rejets", "Combien de rejets ?", draft, "Synthèse"])

    def test_group_ticket_keeps_the_complete_draft_out_of_recipient_inboxes(self):
        with TemporaryDirectory() as tmp, patch.object(relay, "ROOT", Path(tmp)):
            payload = {"project": tmp, "thread": "thread", "mode": "group-claude+codex",
                       "body": "Swift. @Claude PRIVÉ_A @Codex PRIVÉ_B", "models": "{}"}
            project = Path(tmp).resolve()
            with patch.object(relay.sys, "stdin", io.StringIO(json.dumps(payload))), \
                 patch.object(relay, "models", return_value={}):
                relay.app_command(self.db, "--send-chat")
            (number, topic, subject, body), = self.db.execute("SELECT id,topic,subject,body_md FROM messages")
            self.assertNotIn("PRIVÉ", subject + body)
            self.assertRegex(topic, r"^mac-chat-group-12--[a-f0-9]{32}$")
            self.assertTrue(all(len(f"mac-chat-{key}--" + "0"*32 + "--ref1") <= 64 for key in relay.GROUP_TOPICS.values()))
            for agent, own, other in [(relay.CLAUDE, "PRIVÉ_A", "PRIVÉ_B"), (relay.CODEX, "PRIVÉ_B", "PRIVÉ_A")]:
                history = str(relay.chat_history(self.db, project, "thread", number + 1, [agent]))
                self.assertIn(own, history)
                self.assertNotIn(other, history)

    def test_group_question_does_not_block_another_recipient(self):
        mode = "group-12"
        root = self.mail(relay.USER, mode, "@Claude et @Codex Comparez.", [relay.CLAUDE, relay.CODEX])
        with TemporaryDirectory() as tmp:
            path = Path(tmp) / "pending.json"
            state = {"cursor": root-1, "target": root}
            with patch.object(relay, "ask", side_effect=[relay.inline_questions.AwaitingAnswer(), "Réponse Codex", "Réponse Claude"]) as ask, \
                 patch.object(relay, "notify"):
                relay.handle_chat(self.db, state, path, Path("/project"), {})
                self.assertEqual(state["waiting"], "question")
                relay.handle_chat(self.db, state, path, Path("/project"), {})
                self.assertEqual([call.args[0] for call in ask.call_args_list], [relay.CLAUDE, relay.CODEX, relay.CLAUDE])
                self.assertFalse(path.exists())

    def test_mockup_handoff_waits_for_the_users_decision(self):
        body = ("J’aimerais que tu propre une maquette pour que quand on hover une session au lieu de "
                "d’avoir les 3 petites points, on est un raccours pour pin ou archiver une discussion "
                "comme dans Codex **@Codex**  puis une fois la maquette validé j’aimerais que "
                "**@Claude** passe à l’implementation")
        for choice in ("0", "1", "other"):
            with self.subTest(choice=choice), TemporaryDirectory() as tmp, patch.object(relay, "ROOT", Path(tmp)), \
                    patch.object(relay, "ask", side_effect=["MAQUETTE-42", "Suite"]) as ask, patch.object(relay, "notify"):
                project = Path(tmp).resolve()
                payload = dict(project=str(project), thread="thread", mode="group-claude+codex", body=body)
                with patch.object(relay.sys, "stdin", io.StringIO(json.dumps(payload))):
                    relay.app_command(self.db, "--send-chat")
                number = self.db.execute("SELECT max(id) FROM messages").fetchone()[0]
                path = Path(tmp) / "job.json"
                state = {"cursor": number - 1, "target": number}
                relay.handle_chat(self.db, state, path, project, {})
                self.assertEqual([call.args[0] for call in ask.call_args_list], [relay.CODEX])
                self.assertIn("pin ou archiver", ask.call_args.args[1])
                self.assertFalse(ask.call_args.kwargs["project_edits"])
                self.assertNotIn("implementation", ask.call_args.args[1])
                self.assert_reply(number, relay.CODEX, [relay.USER], "MAQUETTE-42")
                relay.handle_chat(self.db, json.loads(path.read_text()), path, project, {})
                ask.assert_called_once()
                with closing(sqlite3.connect(Path(tmp) / "runtime.sqlite3")) as runtime, runtime:
                    (turn,), = runtime.execute("SELECT turn_id FROM chat_questions")
                    relay.inline_questions.respond(runtime, project, number, turn, choice, "À revoir")
                    self.assertIsNone(relay.inline_questions.latest(runtime, project, number, number, "Claude Code"))
                relay.handle_chat(self.db, json.loads(path.read_text()), path, project, {})
                if choice == "0":
                    self.assertEqual([call.args[0] for call in ask.call_args_list], [relay.CODEX, relay.CLAUDE])
                    self.assertIn("MAQUETTE-42", ask.call_args.args[1])
                    self.assertIn("passe à l’implementation", ask.call_args.args[1])
                    self.assertTrue(ask.call_args.kwargs["project_edits"])
                else:
                    ask.assert_called_once()
                self.assertFalse(path.exists())

    def test_group_shares_published_replies_but_scopes_the_assignment(self):
        body = "`@Claude` @Codex FIRST @Claude SECOND"
        project = relay.ROOT.resolve()
        payload = dict(project=str(project), thread="thread", mode="group-claude+codex", body=body)
        with patch.object(relay.sys, "stdin", io.StringIO(json.dumps(payload))):
            relay.app_command(self.db, "--send-chat")
        with patch.object(relay, "ask", side_effect=["PUBLIC_RESULT", "OK"]) as ask, patch.object(relay, "notify"):
            relay.handle_chat(self.db, {"cursor": 0}, project / "job.json", project, {})
        self.assertEqual([call.args[0] for call in ask.call_args_list], [relay.CODEX, relay.CLAUDE])
        self.assertIn("PUBLIC_RESULT", ask.call_args.args[1])
        self.assertIn("SECOND", ask.call_args.args[1])
        self.assertNotIn("FIRST", ask.call_args.args[1])

    def test_synthesis_requires_both_published_replies_after_retry(self):
        members = [relay.CLAUDE, relay.CODEX, relay.GEMINI]
        ticket = "1" * 32
        mode = "group-123--" + ticket
        body = "@Claude attends les retours de @Codex et @Gemini. Synthétise. @Codex tâche X. @Gemini tâche Y."
        deps, _ = relay.wait_clauses(body, members)
        self.assertEqual(deps, {relay.CLAUDE: members[1:]})
        self.assertNotIn("Synthétise", relay.addressed_passage(body, relay.GEMINI, members))
        root = self.mail(relay.USER, mode, "Demande commune", members)

        with TemporaryDirectory() as tmp, patch.object(relay, "ROOT", Path(tmp)):
            options = {"project": "/project", "thread": "thread", "messageBody": body, "models": {}, "extensions": {},
                       "prerequisites": {"Claude Code": ["Codex", "Gemini"]}}
            (Path(tmp) / ("send-" + ticket + ".json")).write_text(json.dumps(options))
            path = Path(tmp) / "job.json"
            state = {"cursor": root - 1, "target": root}
            results = ["REPERE-X", RuntimeError("Connexion requise"), "REPERE-Y", "Synthèse"]
            with patch.object(relay, "ask", side_effect=results) as ask, patch.object(relay, "notify"):
                path.write_text(json.dumps(state))
                relay.process(self.db, path, {}, relay.handle_chat, Path("/project"), {})
                retry = json.loads(path.read_text())
                self.assertEqual(retry["error_agent"], "Gemini")
                self.assertEqual(retry["error"], "Connexion requise")
                self.assertEqual([call.args[0] for call in ask.call_args_list], members[1:])
                relay.handle_chat(self.db, json.loads(path.read_text()), path, Path("/project"), {})
                self.assertEqual([call.args[0] for call in ask.call_args_list], [relay.CODEX, relay.GEMINI, relay.GEMINI, relay.CLAUDE])
                prompt = ask.call_args.args[1]
                for result in ("REPERE-X", "REPERE-Y"):
                    self.assertIn(result, prompt)
                for private in ("tâche X", "tâche Y"):
                    self.assertNotIn(private, prompt)
                self.assertFalse(path.exists())

    def test_wait_must_be_explicit_and_acyclic(self):
        members = [relay.CLAUDE, relay.CODEX]
        self.assertEqual(relay.wait_clauses("@Claude n’attends pas Codex. `@Codex attends Claude`", members)[0], {})
        deps, _ = relay.wait_clauses("@Claude attends le retour de Codex. @Codex attends le retour de Claude.", members)
        with self.assertRaises(ValueError):
            relay.delivery_order(members, deps)

    def test_selected_group_only_and_resume(self):
        members = [relay.CODEX, relay.GEMINI, relay.CURSOR]
        mode = "group-codex+gemini+cursor"
        self.mail(relay.USER, "address-claude", "PRIVÉ", [relay.CLAUDE])
        root = self.mail(relay.USER, mode, "Parseur. @Codex signe. @Gemini écris les tests. @Cursor vérifie le tri.", members)
        self.mail(relay.CODEX, mode, "DÉJÀ RÉPONDU", [relay.USER], root)

        with patch.object(relay, "ask", side_effect=["Avis Gemini", "Avis Cursor"]) as ask, \
             patch.object(relay, "notify"), patch.object(relay, "save"):
            relay.handle_chat(self.db, {"cursor": root - 1}, None, Path("/project"), {})
        self.assert_reply(root, relay.GEMINI, [relay.USER], "Avis Gemini")
        self.assert_reply(root, relay.CURSOR, [relay.USER], "Avis Cursor")
        self.assertEqual([call.args[0] for call in ask.call_args_list], members[1:])
        self.assertTrue(all("PRIVÉ" not in call.args[1] and "DÉJÀ RÉPONDU" not in call.args[1] for call in ask.call_args_list))
        self.assertNotIn("Avis Gemini", ask.call_args.args[1])
        self.assertIn(tr("\nCue sends each recipient their instructions and the shared text. Handle only your part. Other recipients receive their instructions separately."), ask.call_args.args[1])
        self.assertIn("écris les tests", ask.call_args_list[0].args[1])
        self.assertNotIn("vérifie le tri", ask.call_args_list[0].args[1])
        self.assertIn("vérifie le tri", ask.call_args_list[1].args[1])
        self.assertNotIn("écris les tests", ask.call_args_list[1].args[1])
        own_history = str(relay.chat_history(self.db, "/project", "thread", root + 10, [relay.GEMINI]))
        self.assertIn("Avis Gemini", own_history)
        self.assertNotIn("Avis Cursor", own_history)
        self.assertNotIn("vérifie le tri", own_history)
        text = "@Claude et @Cursor relisez `@Codex`. @Claude vérifie seul."
        self.assertEqual(relay.addressed_passage(text, relay.CURSOR, list(relay.NAMES)), "relisez `@Codex`.")
        history = relay.chat_history(self.db, "/project", "thread", root + 10, [relay.CLAUDE])
        self.assertEqual([row[1] for row in history], ["PRIVÉ"])

    def test_direct_delivery_in_both_directions(self):
        for agent, mode in [(relay.CLAUDE, "address-claude"), (relay.CODEX, "address-codex"),
                            (relay.GEMINI, "address-gemini"), (relay.CURSOR, "address-cursor")]:
            number = self.mail(relay.USER, mode, "Vérifie le fichier Swift", [agent])
            with patch.object(relay, "ask", return_value="Vérifié") as ask, \
                 patch.object(relay, "notify"), patch.object(relay, "save"):
                relay.handle_chat(self.db, {"cursor": number-1}, None, Path("/project"), {})
                self.assertEqual(ask.call_count, 1)
                self.assertEqual(ask.call_args.args[0], agent)
                self.assert_reply(number, agent, [relay.USER], "Vérifié")


if __name__ == "__main__":
    unittest.main()
