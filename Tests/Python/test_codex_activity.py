"""Keep live command descriptions accurate without persisting shell arguments or output."""
from localization import tr
import json
from pathlib import Path
import sqlite3
import unittest

import runtime_events


class CommandActivityTests(unittest.TestCase):
    def test_recorded_actions_and_cli_reads(self):
        describe = runtime_events.command_activity
        self.assertEqual(describe("/bin/zsh -lc 'rtk proxy nl -ba BatchWindow.swift'"), tr("Read ") + "BatchWindow.swift")
        self.assertEqual(describe("rg --files"), tr("List files"))
        self.assertEqual(describe("", [{"type": "read", "path": "/tmp/A.swift"}]), tr("Read ") + "A.swift")
        self.assertEqual(describe("rg secret marker"), tr("Search files"))
        self.assertNotIn("secret", describe("curl -H secret"))

    def test_completion_preserves_live_description(self):
        db = sqlite3.connect(":memory:")
        self.addCleanup(db.close)
        runtime_events.prepare(db)
        turn = runtime_events.Turn(db, "Codex")
        turn.start(Path("/p"), 9, "", False, "test")
        item = {"type": "command_execution", "id": "item_1"}
        turn.consume(json.dumps({"type": "item.started", "item": item | {"command": "swift test"}}))
        self.assertEqual(turn.tasks["item_1"]["status"], "running")
        turn.consume(json.dumps({"type": "item.completed", "item": item | {"status": "completed"}}))
        saved = json.loads(db.execute("SELECT tasks FROM turns").fetchone()[0])
        self.assertEqual((saved[0]["title"], saved[0]["status"]), (tr("Run Swift tests"), "completed"))
        self.assertEqual(db.execute("SELECT title,status FROM turn_steps ORDER BY id").fetchall(),
                         [(tr("Run Swift tests"), "running"), (tr("Run Swift tests"), "completed")])
