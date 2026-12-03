"""Verify the CLI configuration of discussions without using a provider account."""
import json
import os
from pathlib import Path
import sqlite3
import tempfile
import unittest
from unittest.mock import patch

import runtime_events
import mailbox_relay as relay
from localization import tr
from test_chat_audience import mailbox


class DirectProviderTests(unittest.TestCase):
    def test_project_edits_in_direct_chats(self):
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            project = root / "example"
            project.mkdir()
            db = mailbox(self, root / "mail.sqlite", project)
            for mode, agent, writable in [
                ("address-claude", relay.CLAUDE, True), ("address-codex", relay.CODEX, True),
                ("duo", relay.CLAUDE, False),
            ]:
                with self.subTest(mode=mode):
                    request = relay.publish_mail(db, project, relay.USER, [agent], "Applique le correctif.",
                                                 subject="Correction", thread=mode, topic="mac-chat-" + mode)

                    def check_launch(args, prompt, cwd, timeout, turn):
                        self.assertEqual(cwd, project)
                        self.assertEqual(tr("Work in read-only mode.") in prompt, not writable)
                        answer = {"message": "OK", "cue_question": None}
                        if turn.agent == "Claude Code":
                            tools = args[args.index("--tools") + 1].split(",")
                            self.assertEqual("Edit" in tools, writable)
                            self.assertEqual("Write" in tools, writable)
                            self.assertNotIn("Bash", tools)
                            allowed = args[args.index("--allowedTools") + 1].split(",")
                            self.assertNotIn("Edit", allowed)
                            self.assertNotIn("Write", allowed)
                            self.assertEqual(args[args.index("--permission-mode") + 1],
                                             "acceptEdits" if writable else "dontAsk")
                            turn.result = {"structured_output": answer}
                        else:
                            self.assertEqual(args[args.index("--sandbox") + 1],
                                             "workspace-write" if writable else "read-only")
                            Path(args[args.index("-o") + 1]).write_text(json.dumps(answer))
                            turn.codex_done = True

                    with patch.object(relay, "ROOT", root), patch.object(relay, "notify"), \
                         patch.object(runtime_events, "response_guides", return_value=[]), \
                         patch.object(runtime_events, "stream", side_effect=check_launch) as launch:
                        relay.handle_chat(db, {"cursor": request - 1}, root / "queue.json", project, {})
                    self.assertEqual(launch.call_count, len(relay.MODES[mode]))

    def answer(self, agent, executable, events, model):
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            cli = root / executable
            cli.write_text("#!/usr/bin/env python3\nimport pathlib, sys, json\n"
                           "pathlib.Path('received.json').write_text(json.dumps([sys.argv[1:], sys.stdin.read()]))\n"
                           + "\n".join(f"print({json.dumps(event)!r})" for event in events))
            cli.chmod(0o700)
            with patch.dict(os.environ, PATH=str(root) + ":" + os.environ["PATH"]):
                answer = runtime_events.ask(root, agent, "Question fictive", model, root, 1, False, None, None)
            args, prompt = json.loads((root / "received.json").read_text())
            self.assertIn("Question fictive", prompt)
            self.assertEqual(args[args.index("--model") + 1], model)
            db = sqlite3.connect(root / "runtime.sqlite3")
            try:
                self.assertEqual(db.execute("SELECT agent,model,status FROM turns").fetchone(), (agent, model, "completed"))
            finally:
                db.close()
            return args, answer

    def test_gemini_stream(self):
        args, answer = self.answer("Gemini", "gemini", [
            {"type": "init", "session_id": "test"},
            {"type": "message", "role": "user", "content": "Question fictive"},
            {"type": "message", "role": "assistant", "content": "Bon", "delta": True},
            {"type": "message", "role": "assistant", "content": "jour", "delta": True},
            {"type": "result", "status": "success"},
        ], "gemini-fixture")
        self.assertEqual(answer, "Bonjour")
        self.assertEqual(args[args.index("--approval-mode") + 1], "default")
        self.assertEqual(args[args.index("--allowed-tools") + 1], "read_file")

    def test_cursor_ask(self):
        args, answer = self.answer("Cursor Agent", "cursor-agent", [
            {"type": "result", "subtype": "success", "is_error": False, "result": "Bonjour"},
        ], "cursor-fixture")
        self.assertEqual(answer, "Bonjour")
        self.assertEqual(args[args.index("--mode") + 1], "ask")
        self.assertNotIn("--force", args)
