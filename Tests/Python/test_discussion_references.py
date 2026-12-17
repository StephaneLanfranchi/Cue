"""Exercise UI payloads, mailbox routing, deferred replies and audience boundaries together."""
import io
import json
from pathlib import Path
import sys
import tempfile
import unittest
from unittest.mock import patch

import mailbox_relay as relay
import test_chat_audience


class ReferenceExchangeTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name).resolve()
        self.projects = [self.root / name for name in ("App", "Tests")]
        for folder in self.projects:
            folder.mkdir()
        self.db = test_chat_audience.mailbox(self, self.root / "mail.sqlite", *self.projects)
        for name, value in (("ROOT", self.root), ("notify", lambda *_: None), ("models", dict)):
            item = patch.object(relay, name, value)
            item.start()
            self.addCleanup(item.stop)

    def send(self, project, thread, topic, sender, to, body):
        return relay.publish_mail(self.db, project, sender, [to], body, thread=thread, topic=topic, subject="Sujet")

    def test_two_destinations_context_isolation_resume_and_synthesis(self):
        a,b = self.projects
        history_b = self.send(a,"B","mac-chat-address-codex",relay.USER,relay.CODEX,"Locale B")
        history_c = self.send(b,"C","mac-chat-address-claude",relay.USER,relay.CLAUDE,"Locale C")
        self.send(a,"A","mac-chat-address-claude",relay.USER,relay.CLAUDE,"Privé A")
        refs = [{"title":t, "location":relay.discussion_location(str(p),i,t),"text":"","scope":"link",
                 "replyAgent":agent,"sourceMessageID":m,"question":"- Question "+t}
                for t,p,i,agent,m in [("B",a,1,"Codex",history_b),("C",b,2,"Claude Code",history_c)]]
        payload = dict(project=str(a),thread="A",originTitle="Fil A",body="Compare leurs avis",mode="address-claude",
                       references=json.dumps(refs))
        with patch.object(sys, "stdin", io.StringIO(json.dumps(payload))):
            relay.app_command(self.db,"--send-chat")
        origin = self.db.execute("SELECT max(id) FROM messages").fetchone()[0]
        path = self.root / "source.json"
        def turn(agent,prompt,*args,**kw):
            if prompt.endswith("Combien de tests ?") or any(label + "Combien de tests ?" in prompt for label in ("Current message:\n", "Message actuel :\n")):
                self.assertEqual(agent,relay.CODEX)
                self.assertNotIn("Locale C",prompt)
                return "Détail B : trois tests"
            if "Question B" in prompt and "Locale B" in prompt:
                self.assertEqual(agent,relay.CODEX)
                self.assertNotIn("Question C",prompt)
                self.assertNotIn("Privé A",prompt)
                return "Retour B"
            if "Question C" in prompt and "Locale C" in prompt:
                self.assertEqual(agent,relay.CLAUDE)
                self.assertNotIn("Locale B",prompt)
                self.assertNotIn("Privé A",prompt)
                return "Retour C"
            self.assertIn("Retour B",prompt)
            self.assertIn("Retour C",prompt)
            self.assertNotIn("Locale B",prompt)
            self.assertNotIn("Locale C",prompt)
            if "Détail B : trois tests" not in prompt:
                return json.dumps({"cue_discussion":1, "question":"Combien de tests ?"})
            return "Synthèse A"
        with patch.object(relay,"ask",side_effect=turn) as ask:
            relay.handle_chat(self.db,{"cursor":origin-1},path,a,{})
            deferred = path.with_suffix(f".waiting-{origin}.json")
            relay.handle_chat(self.db,json.loads(deferred.read_text()),deferred,a,{})
            self.assertEqual(ask.call_count,0)
            children = self.db.execute("SELECT id,project_id FROM messages WHERE id>? ORDER BY id",(origin,)).fetchall()
            self.assertEqual(len(children),2)
            for number,pid in children:
                relay.handle_chat(self.db,{"cursor":number-1},self.root/f"p{pid}.json",self.projects[pid-1],{})
            relay.handle_chat(self.db,json.loads(deferred.read_text()),deferred,a,{})
            self.assertEqual(ask.call_count,3)
            self.assertTrue(deferred.exists())
            relay.handle_chat(self.db,json.loads(deferred.read_text()),deferred,a,{})
            child=self.db.execute("SELECT id FROM messages WHERE body_md='Combien de tests ?' AND thread_id='B'").fetchone()[0]
            relay.handle_chat(self.db,{"cursor":child-1},self.root/"b-follow.json",a,{})
            relay.handle_chat(self.db,json.loads(deferred.read_text()),deferred,a,{})
            self.assertEqual(ask.call_count,5)
            self.assertFalse(deferred.exists())
        self.assertEqual(self.db.execute("SELECT body_md FROM messages ORDER BY id DESC LIMIT 1").fetchone()[0],"Synthèse A")
        self.assertEqual(len(list(self.root.glob("send-*.json"))),4)
        history=relay.chat_history(self.db,a,"A",999,[relay.CODEX])
        self.assertEqual(history,[])

    def test_reference_snapshot_reaches_only_its_recipient_and_survives_follow_up(self):
        project = self.projects[0]
        ref = dict(title="Review @Gemini", scope="conversation", text="Codex — Résumé 731")
        body = "@Claude Read “Review @Gemini” @Codex Check formatting"
        self.assertNotIn("@Gemini", relay.mask_reference_titles(body, [ref]))
        self.assertEqual(relay.visible_references(body, "Check formatting", [ref]), {})
        payload = dict(project=str(project), thread="A", mode="address-claude",
                       body="Summarize the review", references=json.dumps([ref]))
        with patch.object(sys, "stdin", io.StringIO(json.dumps(payload))):
            relay.app_command(self.db, "--send-chat")
        with patch.object(relay, "ask", return_value="OK") as ask:
            relay.handle_chat(self.db, {"cursor": 0}, self.root / "source.json", project, {})
            self.assertIn("Résumé 731", ask.call_args.args[1])
        for agent, expected in ((relay.CLAUDE, True), (relay.CODEX, False)):
            history = relay.shared_messages(self.db, project, "A", 999, agent=agent)
            self.assertEqual("Résumé 731" in str(history), expected)

    def test_ambiguous_group_references_do_not_reach_recipients_or_history(self):
        project = self.projects[0]
        refs = []
        for thread, text in [("A", "alpha-119"), ("B", "beta-852")]:
            key = self.send(project, thread, "mac-chat-address-claude", relay.USER, relay.CLAUDE, text)
            refs.append(dict(location=relay.discussion_location(*relay.discussion_address(self.db, key)),
                             title="Release", text=text, scope="conversation", sourceMessageID=key))
        payload = dict(project=str(project), thread="C", mode="group-claude+codex",
                       body="@Claude Summarize “Release” @Codex Verify “Release”", references=json.dumps(refs))
        with patch.object(sys, "stdin", io.StringIO(json.dumps(payload))), self.assertRaisesRegex(ValueError, "title|titre"):
            relay.app_command(self.db, "--send-chat")
        self.assertFalse(self.db.execute("SELECT 1 FROM messages WHERE thread_id='C'").fetchone())
        # Older saved group messages can still have ambiguous titles.
        self.assertEqual(relay.visible_references(payload["body"], "Summarize “Release”", refs), {})

        refs[1]["title"] = "Release (2)"
        payload.update(body="@Claude Summarize “Release” @Codex Verify “Release (2)”", references=json.dumps(refs))
        with patch.object(sys, "stdin", io.StringIO(json.dumps(payload))):
            relay.app_command(self.db, "--send-chat")
        with patch.object(relay, "ask", return_value="OK") as ask:
            relay.handle_chat(self.db, {"cursor": key}, self.root / "source.json", project, {})
        self.assertEqual(ask.call_count, 2)
        for call in ask.call_args_list:
            agent, prompt = call.args[:2]
            history = relay.shared_messages(self.db, project, "C", 999, agent=agent)
            for text in (prompt, str(history)):
                self.assertEqual([ref["text"] for ref in refs if ref["text"] in text],
                                 ["alpha-119" if agent == relay.CLAUDE else "beta-852"])

    def test_group_reference_scope_applies_to_the_turn_and_later_messages(self):
        project = self.projects[0]
        for index, title in enumerate(("“Review @Gemini”", "«Review @Gemini»")):
            thread = str(index)
            ref = dict(title="Review @Gemini", scope="passage", text="Private excerpt 927")
            payload = dict(project=str(project), thread=thread, mode="group-claude+codex",
                           body=f"@Claude Summarize {title} @Codex Check formatting", references=json.dumps([ref]))
            with patch.object(sys, "stdin", io.StringIO(json.dumps(payload))):
                relay.app_command(self.db, "--send-chat")
            number = self.db.execute("SELECT max(id) FROM messages").fetchone()[0]
            with patch.object(relay, "ask", return_value="OK") as ask:
                relay.handle_chat(self.db, {"cursor": number-1}, self.root / "source.json", project, {})
                self.assertEqual(ask.call_count, 2)
                for call in ask.call_args_list:
                    agent, prompt = call.args[:2]
                    history = relay.shared_messages(self.db, project, thread, 999, agent=agent)
                    for text in (prompt, str(history)):
                        self.assertEqual("Private excerpt 927" in text, agent == relay.CLAUDE)

    def test_link_does_not_grant_read_access(self):
        self.assertNotIn("secret",relay.reference_context([dict(title="Fil",text="",scope="link")]))
        with self.assertRaises(ValueError):
            relay.reference_context([dict(title="Fil",text="secret",scope="link")])
        self.assertEqual(relay.collect_discussion_replies(self.db,{"references":[{"scope":"link"}]},1,"Question"),"")
