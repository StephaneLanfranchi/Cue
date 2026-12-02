import json
import sqlite3
import unittest
from unittest.mock import patch
from uuid import uuid4

import shared_plan as plan


class SharedPlanTests(unittest.TestCase):
    def setUp(self):
        self.db = sqlite3.connect(":memory:", isolation_level=None)
        self.addCleanup(self.db.close)
        self.req = dict(id=str(uuid4()), project="/private-project", thread="private-thread", agent="Claude Code",
                        model="", base="0", instruction="Préparer le test")
        self.step = {"title": "Tester le cas vide", "status": "todo"}

    def test_handoff_scope_and_retries(self):
        with patch.object(plan.peer_opinion, "consult", return_value=json.dumps([self.step])) as provider:
            plan.update(self.db, self.req)
            plan.update(self.db, self.req)
            self.assertEqual(provider.call_count, 1)
            second = dict(self.req, id=str(uuid4()), base="1", agent="Codex", instruction="Mettre à jour")
            plan.update(self.db, second)
            _, agent, _, prompt = provider.call_args.args
            self.assertEqual(agent, "Codex")
            self.assertIn(self.step["title"], prompt)
            for private in [self.req["project"], self.req["thread"], self.req["instruction"]]:
                self.assertNotIn(private, prompt)
            with self.assertRaisesRegex(ValueError, "changé|changed"):
                plan.update(self.db, dict(second, id=str(uuid4())))
            for key in ["project", "thread"]:
                plan.update(self.db, dict(self.req, id=str(uuid4()), **{key: "another"}))
                self.assertNotIn(self.step["title"], provider.call_args.args[-1])
        self.assertEqual(self.db.execute("SELECT revision,agent FROM cue_plan_updates WHERE project=? AND thread=? ORDER BY revision",
            (self.req["project"], self.req["thread"])).fetchall(), [(1, "Claude Code"), (2, "Codex")])

    def test_failed_or_overlapping_request_preserves_plan(self):
        def changed_while_running(*_):
            with self.assertRaisesRegex(ValueError, "en cours|in progress"):
                plan.update(self.db, dict(self.req, id=str(uuid4())))
            return json.dumps([self.step])
        with patch.object(plan.peer_opinion, "consult", side_effect=changed_while_running):
            plan.update(self.db, self.req)
        with patch.object(plan.peer_opinion, "consult", return_value='[{"title":"Test","status":"unknown"}]'):
            with self.assertRaisesRegex(ValueError, "plan valide|valid plan"):
                plan.update(self.db, dict(self.req, id=str(uuid4()), base="1"))
        self.assertEqual(self.db.execute("SELECT count(*) FROM cue_plan_updates WHERE revision IS NOT NULL").fetchone()[0], 1)
        self.assertEqual(self.db.execute("SELECT count(*) FROM cue_plan_updates WHERE error IS NOT NULL").fetchone()[0], 1)
