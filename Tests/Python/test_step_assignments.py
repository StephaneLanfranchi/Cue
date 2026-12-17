import json
import os
import sqlite3
import time
import unittest
from types import SimpleNamespace

from planning import step_assignments as assignments
from shared_plan import SCHEMA, parse_steps


class PlanAssignmentTests(unittest.TestCase):
    def setUp(self):
        self.db = sqlite3.connect(":memory:")
        self.addCleanup(self.db.close)
        self.db.execute(SCHEMA)
        self.db.execute("CREATE TABLE turns(id,project,agent,request_id,status)")
        self.db.execute("INSERT INTO turns VALUES('turn','/demo','Codex',42,'running')")
        assignments.bind(self.db, SimpleNamespace(id="turn", agent="Codex"), "shared", {"Claude Code": "", "Codex": ""})
        self.steps = [{"title": "Implémenter", "status": "doing"}, {"title": "Tester", "status": "todo"}]
        for thread in ("shared", "private"):
            self.db.execute("INSERT INTO cue_plan_updates VALUES(?,?,?,?,?,?,?,?,NULL)",
                            (thread, "/demo", thread, "Claude Code", os.getpid(), time.time(), 1, json.dumps(self.steps)))
        self.db.commit()

    def assign(self, changes, revision=1):
        return assignments.call(self.db, "turn", "shared", "AssignPlanSteps",
                                {"revision": revision, "assignments": changes})

    def test_scoped_reassignment_and_repeat(self):
        changes = [{"step": 2, "agent": "Codex"}, {"step": 1, "agent": "Claude Code"}]
        self.assign(changes)
        self.assign(changes, revision=2)
        self.assertEqual(assignments.current(self.db, "/demo", "private")[0], 1)
        revision, raw = assignments.current(self.db, "/demo", "shared")
        self.assertEqual(revision, 2)
        self.assertEqual(parse_steps(raw), [dict(self.steps[0], assignee="Claude Code"), dict(self.steps[1], assignee="Codex")])
        with self.assertRaisesRegex(ValueError, "changé|changed"):
            self.assign([{"step": 2, "agent": "Claude Code"}])
        self.assign([{"step": 2, "agent": "Claude Code"}], revision=2)
        self.assertEqual(assignments.current(self.db, "/demo", "shared")[0], 3)

    def test_invalid_batch_inactive_turn_and_concurrent_update(self):
        for invalid in [{"step": 2, "agent": "autre"}, {"step": 1, "agent": "Codex"}, {"step": 3, "agent": "Codex"}]:
            with self.assertRaises(ValueError):
                self.assign([{"step": 1, "agent": "Claude Code"}, invalid])
        with self.db:
            self.db.execute("INSERT INTO cue_plan_updates VALUES('pending','/demo','shared','Codex',?,0,NULL,NULL,NULL)", (os.getpid(),))
        with self.assertRaisesRegex(ValueError, "en cours|in progress"):
            self.assign([{"step": 2, "agent": "Codex"}])
        with self.db:
            self.db.execute("UPDATE turns SET status='completed'")
        with self.assertRaisesRegex(ValueError, "indisponible|unavailable"):
            self.assign([{"step": 2, "agent": "Codex"}])
        self.assertEqual(assignments.current(self.db, "/demo", "shared")[0], 1)
