"""Verify direct chats with read-only CLIs without using a provider account."""
import json
import os
from pathlib import Path
import sqlite3
import tempfile
import unittest
from unittest.mock import patch

import runtime_events


class DirectProviderTests(unittest.TestCase):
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
