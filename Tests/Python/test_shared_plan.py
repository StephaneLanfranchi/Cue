import json
import sqlite3
import unittest
from unittest.mock import patch
from uuid import uuid4

import shared_plan as plan


class SharedPlanTests(unittest.TestCase):
    def edit(self, *steps):
        revision = self.db.execute("SELECT max(revision) FROM cue_plan_updates").fetchone()[0] or 0
        req = dict(self.req, id=str(uuid4()), base=revision)
        with patch.object(plan, "request_plan", return_value=json.dumps(steps)):
            plan.update(self.db, req)
        return json.loads(self.db.execute("SELECT steps FROM cue_plan_updates WHERE revision=?", (revision+1,)).fetchone()[0])

    def test_equivalent_titles_preserve_owners_and_locked_job_identity(self):
        self.db.execute(plan.SCHEMA)
        first = dict(self.step, title="Re\u0301sume\u0301  client", assignee="Codex", status="doing")
        other = dict(self.step, title="Resume client", assignee="Claude Code")
        self.edit(first, other)
        plan.parallel_steps.prepare(self.db)
        self.db.execute("""INSERT INTO parallel_steps(project,thread,request,agent,title,instruction,model,status)
            VALUES(?,?,1,'Codex',?,'test','','running')""", (self.req["project"],self.req["thread"],first["title"]))
        variant = dict(self.step, title="RÉSUMÉ client", status="doing")
        self.assertEqual(self.edit(dict(self.step, title="Resume  client"), variant), [other, first])
        for change in (dict(variant, status="done"), dict(variant, assignee="Claude Code"), dict(variant, title="New")):
            with self.assertRaises(ValueError):
                self.edit(other, change)

    def test_legacy_variants_keep_separate_owners_and_new_duplicates_are_rejected(self):
        first = dict(self.step, title="Review login", assignee="Codex")
        second = dict(self.step, title="Review  login", assignee="Claude Code")
        previous = [first, second]
        reordered = [dict(self.step, title=old["title"]) for old in reversed(previous)]
        self.assertEqual(plan.parse_steps(json.dumps(reordered), previous), [second, first])
        for extra in ("Review login", "REVIEW LOGIN", "Review   login"):
            with self.assertRaises(ValueError):
                plan.parse_steps(json.dumps(reordered + [dict(self.step, title=extra)]), previous)

    def test_case_only_edit_preserves_owner_and_locked_title(self):
        old = dict(self.step, title="Review Login", assignee="Codex")
        reply = json.dumps([dict(self.step, title="Review login")])
        self.assertEqual(plan.parse_steps(reply, [old]), [dict(old, title="Review login")])
        self.assertEqual(plan.parse_steps(reply, [old], {old["title"]}), [old])

    def test_renamed_step_keeps_owner_by_source_and_rejects_reused_reference(self):
        self.db.execute(plan.SCHEMA)
        self.edit(dict(self.step, assignee="Codex"), dict(self.step, title="Another"))
        renamed = dict(self.step, title="Verify the empty state", source=1)
        result = self.edit(dict(self.step, title="Another", source=2), renamed)
        self.assertEqual(result[1], dict(self.step, title=renamed["title"], assignee="Codex"))
        with self.assertRaises(ValueError):
            self.edit(renamed, dict(self.step, source=1))

    def setUp(self):
        self.db = sqlite3.connect(":memory:", isolation_level=None)
        self.addCleanup(self.db.close)
        self.req = dict(id=str(uuid4()), project="/private-project", thread="private-thread", agent="Claude Code",
                        model="", base="0", instruction="Préparer le test")
        self.step = {"title": "Tester le cas vide", "status": "todo"}

    def test_handoff_scope_and_retries(self):
        with patch.object(plan, "request_plan", return_value=json.dumps([self.step])) as provider:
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
        with patch.object(plan, "request_plan", side_effect=changed_while_running):
            plan.update(self.db, self.req)
        with patch.object(plan, "request_plan", return_value='[{"title":"Test","status":"unknown"}]'):
            with self.assertRaisesRegex(ValueError, "plan valide|valid plan"):
                plan.update(self.db, dict(self.req, id=str(uuid4()), base="1"))
        self.assertEqual(self.db.execute("SELECT count(*) FROM cue_plan_updates WHERE revision IS NOT NULL").fetchone()[0], 1)
        self.assertEqual(self.db.execute("SELECT count(*) FROM cue_plan_updates WHERE error IS NOT NULL").fetchone()[0], 1)
