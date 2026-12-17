from contextlib import closing
import json
from pathlib import Path
import sqlite3
import tempfile
import unittest
from unittest.mock import patch

from discussions import inline_questions as questions
from localization import tr
import runtime_events as runtime
import mailbox_relay as relay


class InlineQuestionTests(unittest.TestCase):
    def test_response_format_belongs_to_the_visible_message_only_with_guides(self):
        from discussions import inline_questions
        base = inline_questions.output_schema()["properties"]
        guided = inline_questions.output_schema(has_guides=True)["properties"]
        self.assertNotIn("description", base["message"])
        self.assertIn("Output Format", guided["message"]["description"])
        self.assertEqual(guided["cue_question"], base["cue_question"])

    def test_budget_is_read_from_the_applicable_per_message_rule(self):
        personal = {"text": "- Aim for under 1,000 characters per message, final report included. Go beyond only when necessary."}
        project = {"text": "Aim for under 700 characters per message."}
        self.assertEqual(questions.reply_budget([personal]), (999, "Go beyond only when necessary."))
        self.assertEqual(questions.reply_budget([personal, project]), (699, ""))
        self.assertIsNone(questions.reply_budget([{"text": "Accept inputs of 1,000 characters."}]))

    def test_chat_checks_the_whole_markdown_message_before_publishing(self):
        budget = (999, "Go beyond only when the user asks for detail.")
        prefix = "**Résultat**\n"
        short = prefix + "é" * (999 - len(prefix))
        self.assertEqual(questions.unpack({"message": short}, budget=budget), short)
        for over in (short + "x", {"text": short + "x", "reason": " "}):
            with self.assertRaises(RuntimeError):
                questions.unpack({"message": over}, budget=budget)
        extended = {"message": {"text": short + "x", "reason": "L’utilisateur a demandé le rapport intégral."}}
        self.assertEqual(questions.unpack(extended, budget=budget), short + "x")
        with self.assertRaises(RuntimeError):
            questions.unpack(extended, budget=(999, ""))
        ordinary = questions.output_schema(has_guides=True, budget=budget)["properties"]["message"]
        self.assertEqual(ordinary["anyOf"][0]["maxLength"], 999)
        self.assertNotIn("maxLength", questions.output_schema(has_guides=True)["properties"]["message"])
        question = {"cue_question": self.q, "message": ""}
        self.assertEqual(questions.parse(questions.unpack(question, budget=budget)), self.q)

    def setUp(self):
        scratch = tempfile.TemporaryDirectory()
        self.addCleanup(scratch.cleanup)
        self.root = Path(scratch.name)
        self.project = self.root / "project"
        self.project.mkdir()
        self.q = {"title":"Valeur invalide ?", "context":"Conversion d’un identifiant.",
                  "choices":[{"label":"Ignorer","detail":"Poursuivre."},{"label":"Échouer","detail":"Renvoyer une erreur."}]}

    def test_scoped_question_survives_restart_and_duplicate_submissions(self):
        def ask():
            return runtime.ask(self.root,"Codex","demande","model-A",self.project,17,False,None,None,
                               interactive_parent=17, project_edits=True)

        def invoke(root, turn, prompt, model, cwd, receipt, session, extension, **kwargs):
            if session:
                self.assertEqual((model,session),("model-A","session-1"))
                self.assertIn("Ignorer",prompt)
                self.assertIn(tr("Apply changes in this project when the user requests or approves them."), prompt)
                self.assertTrue(kwargs["project_edits"])
                return "Proposition terminée"
            turn.update(session_id="session-1")
            return json.dumps({"cue_question":self.q})

        with patch.object(runtime,"invoke",side_effect=invoke) as calls:
            with self.assertRaises(questions.AwaitingAnswer): ask()
            with self.assertRaises(questions.AwaitingAnswer): ask()
            self.assertEqual(calls.call_count,1)
            with closing(sqlite3.connect(self.root/"runtime.sqlite3")) as db, db:
                key = questions.latest(db,self.project,17,17,"Codex")[0]
                self.assertIsNone(questions.latest(db,self.project,17,17,"Claude Code"))
                self.assertIsNone(questions.latest(db,self.project,17,28,"Codex"))
                for project,request,option,text in [(self.root,17,"0",""),(self.project,18,"0",""),
                                                     (self.project,17,"other","  "),(self.project,17,"4","")]:
                    with self.assertRaises(ValueError):
                        questions.respond(db,project,request,key,option,text)
                questions.respond(db,self.project,17,key,"0","")
                with self.assertRaises(ValueError): questions.respond(db,self.project,17,key,"1","")
            self.assertEqual(ask(),"Proposition terminée")
            self.assertEqual(ask(),"Proposition terminée")
            self.assertEqual(calls.call_count,2)

    def test_reference_clarification_starts_a_new_edit_round_only_once(self):
        def ask(prompt, reference_round):
            return runtime.ask(self.root, "Codex", prompt, "", self.project, 21, False, None, None,
                               interactive_parent=21, project_edits=True, reference_round=reference_round)

        with patch.object(runtime, "invoke", side_effect=["Clarify", "Edited"]) as calls:
            self.assertEqual(ask("Initial request", 0), "Clarify")
            self.assertEqual(ask("With the requested answer", 1), "Edited")
            self.assertEqual(ask("Same answer plus newer chat history", 1), "Edited")
            self.assertEqual(calls.call_count, 2)

    def test_clients_without_resumable_sessions_keep_the_assignment_and_answer(self):
        for agent in ("Gemini", "Cursor Agent"):
            def ask():
                return runtime.ask(self.root, agent, "Mission", "", self.project, 41, False, None, None,
                                   interactive_parent=41)
            with patch.object(runtime, "invoke", side_effect=[json.dumps({"cue_question": self.q}), "OK"]) as calls:
                with self.assertRaises(questions.AwaitingAnswer):
                    ask()
                with self.assertRaises(questions.AwaitingAnswer):
                    ask()
                with closing(sqlite3.connect(self.root / "runtime.sqlite3")) as db, db:
                    key = questions.latest(db, self.project, 41, 41, agent, sessionless=True)[0]
                    questions.respond(db, self.project, 41, key, "0", "")
                self.assertEqual(ask(), "OK")
                self.assertIn("Mission", calls.call_args.args[2])
                self.assertIn("Ignorer", calls.call_args.args[2])

    def test_question_does_not_hold_project_queue(self):
        from test_chat_audience import mailbox
        project = Path("/project")
        db = mailbox(self, self.root / "mail.sqlite", project)
        number = relay.publish_mail(db, project, relay.USER, [relay.CODEX], "Un choix",
                                    subject="Sujet", thread="thread", topic="mac-chat-codex")
        next_request = relay.publish_mail(db, project, relay.USER, [relay.CLAUDE], "Autre demande",
                                         subject="Sujet", thread="thread", topic="mac-chat-claude")
        lane = self.root/"project-1.chat.json"
        deferred = self.root/f"project-1.chat.waiting-{number}.json"
        with patch.object(relay,"ROOT",self.root), patch.object(relay,"ask",side_effect=questions.AwaitingAnswer):
            relay.handle_chat(db,{"cursor":0},lane,project,{})
        self.assertEqual(json.loads(lane.read_text())["cursor"],number)
        self.assertEqual(json.loads(deferred.read_text())["target"],number)
        with patch.object(relay,"ROOT",self.root),patch.object(relay,"ask",return_value="OK"),patch.object(relay,"notify"):
            relay.handle_chat(db,json.loads(lane.read_text()),lane,project,{})
            relay.handle_chat(db,json.loads(deferred.read_text()),deferred,project,{})
        self.assertFalse(deferred.exists())
        self.assertEqual(json.loads(lane.read_text())["cursor"],next_request)
