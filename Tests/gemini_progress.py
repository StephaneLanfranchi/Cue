"""Opt-in test for Gemini CLI's --fake-responses mode, using a disposable home."""
import json
import os
from pathlib import Path
import sys
import unittest
from unittest.mock import patch

root = Path(__file__).resolve().parents[1]
sys.path[:0] = [str(root / "Relay"), str(root / "Tests/Python")]
import test_live_discussion
import mailbox_relay as relay
import runtime_events as runtime


class GeminiProgressTests(test_live_discussion.LiveDiscussionCase):
    def test_receipt_before_gemini_finishes_its_first_prompt(self):
        project = self.root / "sample"
        project.mkdir()
        (project / "initial.txt").write_text("Draft")
        settings = self.root / ".gemini" / "settings.json"
        settings.parent.mkdir()
        settings.write_text(json.dumps({"security": {"auth": {"selectedType": "gemini-api-key"}},
                                        "general": {"enableAutoUpdate": False}}))
        parts = [
            {"functionCall": {"id": "first", "name": "read_file", "args": {"file_path": str(project / "initial.txt")}}},
            {"functionCall": {"id": "signal", "name": "cue_report_progress", "args": {}}},
            {"text": "Updated"},
            {"text": "Fallback"},
        ]
        fixture = self.root / "responses.jsonl"
        with fixture.open("w") as stream:
            for part in parts:
                candidate = {"content": {"parts": [part], "role": "model"}, "finishReason": "STOP"}
                print(json.dumps({"method": "generateContentStream", "response": [{"candidates": [candidate]}]}),
                      file=stream)
        flags = runtime.ACP_CLIENTS["Gemini"] + ("--fake-responses", str(fixture))
        environment = {"HOME": str(self.root), "PATH": os.environ["PATH"], "GEMINI_API_KEY": "offline-test",
                       "GEMINI_CLI_NO_RELAUNCH": "true", "NO_BROWSER": "1"}
        sent = False

        def read():
            nonlocal sent
            if not sent and self.activity.execute("SELECT 1 FROM turn_steps").fetchone():
                sent = True
                self.send("Use Friday")
            return relay.shared_messages(self.db, self.root, "A", self.request)

        live = relay.LiveDiscussion(read)
        with patch.dict(os.environ, environment, clear=True), patch.dict(runtime.ACP_CLIENTS, {"Gemini": flags}):
            answer = relay.ask("gemini", "Check", {}, cwd=project, request_id=self.request, live=live)
        self.assertTrue(live.confirmed)
        self.assertEqual(answer, "Updated")


if __name__ == "__main__":
    unittest.main()
