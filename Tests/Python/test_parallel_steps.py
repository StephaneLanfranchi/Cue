import json
import sqlite3
import tempfile
import threading
import unittest
from unittest.mock import patch
from pathlib import Path
from types import SimpleNamespace

from planning import parallel_steps as parallel
from planning import step_assignments as plan
from shared_plan import SCHEMA


class ParallelWorkTests(unittest.TestCase):
    def setUp(self):
        scratch = tempfile.TemporaryDirectory()
        self.addCleanup(scratch.cleanup)
        self.root = Path(scratch.name).resolve()
        self.project = self.root / "example"
        self.project.mkdir()
        (self.project / "Parser.swift").write_text("initial")
        self.db = sqlite3.connect(self.root / "runtime.sqlite3")
        self.addCleanup(self.db.close)
        self.steps = [dict(title="Corriger", status="todo", assignee="Claude Code"),
                      dict(title="Tester", status="todo", assignee="Codex")]
        self.db.execute(SCHEMA)
        parallel.prepare(self.db)
        self.db.execute("CREATE TABLE turns(id,project,agent,request_id,status)")
        self.db.execute("INSERT INTO turns VALUES('turn',?,'Codex',1,'running')", (str(self.project),))
        plan.bind(self.db, SimpleNamespace(id="turn", agent="Codex"), "fil", {"Claude Code": "", "Codex": ""})
        self.db.execute("INSERT INTO cue_plan_updates VALUES('base',?,'fil','Codex',1,0,1,?,NULL)",
                        (str(self.project),json.dumps(self.steps)))
        self.db.commit()
        self.tasks = [dict(step=1,instruction="première consigne",files=["Parser.swift"]),
                      dict(step=2,instruction="seconde consigne",files=["Tests.swift"])]

    def launch(self):
        return plan.call(self.db, "turn", "fil", "StartParallelSteps", {"revision":1,"tasks":self.tasks})

    def test_conflict_rolls_back_both_reservations(self):
        self.tasks[1]["files"] = ["parser.swift"]
        with self.assertRaisesRegex(ValueError, "Conflit|Conflict"):
            self.launch()
        self.assertEqual(self.db.execute("SELECT COUNT(*) FROM parallel_steps").fetchone()[0],0)
        self.tasks[1]["files"] = ["../Parser.swift"]
        with self.assertRaises(ValueError):
            self.launch()
        self.assertEqual(self.db.execute("SELECT COUNT(*) FROM parallel_files").fetchone()[0],0)

    def test_parallel_scope_retries_review_and_external_edit(self):
        self.launch()
        self.launch()
        self.assertEqual(self.db.execute("SELECT COUNT(*) FROM parallel_steps").fetchone()[0],2)
        together = threading.Barrier(2)
        def ask(root, agent, prompt, *args, live):
            self.assertEqual(live.thread, "fil")
            together.wait(timeout=2)
            if agent == "Codex":
                self.assertNotIn("première consigne",prompt)
                name = "Tests.swift"
            else:
                self.assertNotIn("seconde consigne",prompt)
                name = "Parser.swift"
            return json.dumps({"summary":"Proposition","files":[{"path":name,"content":"candidate"}]})
        self.assertTrue(parallel.run_next(self.root, ask))
        self.assertFalse(parallel.run_next(self.root, ask))
        self.assertEqual(self.db.execute("SELECT status FROM parallel_steps ORDER BY id").fetchall(),
                         [("ready",),("ready",)])
        self.assertFalse((self.project / "Tests.swift").exists())
        def apply(key, name):
            parallel.apply(self.db, {"job":key,"project":str(self.project),"thread":"fil","path":name})
        (self.project / "Parser.swift").write_text("modifié ailleurs")
        with self.assertRaisesRegex(ValueError, "changé|changed"):
            apply(1,"Parser.swift")
        self.assertEqual(parallel.locked_titles(self.db, self.project, "fil"), {"Tester"})
        revision, raw = plan.current(self.db, str(self.project), "fil")
        self.assertEqual(json.loads(raw)[0]["status"], "todo")
        with self.db:
            self.db.execute("UPDATE turns SET request_id=2")
        plan.call(self.db, "turn", "fil", "StartParallelSteps", {"revision": revision, "tasks": self.tasks[:1]})
        self.assertEqual(self.db.execute("SELECT original FROM parallel_files WHERE job=3").fetchone()[0], "modifié ailleurs")
        with self.assertRaises(ValueError):
            apply(1,"Parser.swift")
        apply(2,"Tests.swift")
        apply(2,"Tests.swift")
        self.assertEqual((self.project / "Tests.swift").read_text(),"candidate")
        self.assertEqual((self.project / "Parser.swift").read_text(),"modifié ailleurs")
        self.assertEqual(json.loads(plan.current(self.db,str(self.project),"fil")[1])[1]["status"],"done")

    def test_project_writer_guards_approved_files_and_resolves_aliases(self):
        self.tasks = self.tasks[:1]
        self.launch()
        parallel.run_next(self.root, lambda *args, **kw: json.dumps({
            "summary": "OK", "files": [{"path": "Parser.swift", "content": "candidate"}]}))
        data = dict(job=1, project=str(self.project), thread="fil", path="Parser.swift")
        alias = self.root / "alias"
        alias.symlink_to(self.project)
        with parallel.try_writer(self.root, alias), parallel.try_writer(self.root, self.root):
            with self.assertRaisesRegex(ValueError, "discussion"):
                parallel.apply(self.db, data)
            self.assertEqual(parallel.locked_titles(self.db, self.project, "fil"), {"Corriger"})
            self.assertEqual((self.project / "Parser.swift").read_text(), "initial")
        parallel.apply(self.db, data)
        self.assertEqual((self.project / "Parser.swift").read_text(), "candidate")

    def test_change_during_validation_releases_only_remaining_files(self):
        self.tasks = [dict(step=1, instruction="Edit both", files=["Parser.swift", "Tests.swift"])]
        self.launch()
        parallel.run_next(self.root, lambda *args, **kw: json.dumps({
            "summary": "OK", "files": [{"path": name, "content": "candidate"} for name in self.tasks[0]["files"]]}))
        data = dict(job=1, project=str(self.project), thread="fil")
        parallel.apply(self.db, dict(data, path="Tests.swift"))
        original_copy = parallel.shutil.copy2
        def intervene(source, destination):
            original_copy(source, destination)
            source.write_text("external")
        with patch.object(parallel.shutil, "copy2", intervene), self.assertRaises(ValueError):
            parallel.apply(self.db, dict(data, path="Parser.swift"))
        self.assertEqual((self.project / "Parser.swift").read_text(), "external")
        self.assertEqual((self.project / "Tests.swift").read_text(), "candidate")
        self.assertFalse(parallel.locked_titles(self.db, self.project, "fil"))
        self.assertEqual(json.loads(plan.current(self.db, str(self.project), "fil")[1])[0]["status"], "todo")

    def test_late_correction_reviews_only_the_draft_and_never_requeues_the_sibling(self):
        self.launch()
        calls = []
        def ask(root, agent, prompt, *args, live):
            calls.append(agent)
            if agent == "Codex":
                return json.dumps({"summary":"Tests","files":[{"path":"Tests.swift","content":"tests"}]})
            if not live.checking:
                live.updates = [{"id":3,"kind":"reply","text":"Keep accents"}]
                live.revision = "late"
                content = "draft"
            else:
                self.assertIn("Keep accents", prompt)
                self.assertIn("draft", prompt)
                content = "corrected"
            return json.dumps({"summary":"OK","files":[{"path":"Parser.swift","content":content}]})
        parallel.run_next(self.root, ask)
        self.assertCountEqual(calls, ["Claude Code", "Claude Code", "Codex"])
        self.assertFalse(parallel.run_next(self.root, ask))
        self.assertEqual(self.db.execute("SELECT candidate FROM parallel_files ORDER BY job").fetchall(),
                         [("corrected",),("tests",)])
        self.assertEqual((self.project/"Parser.swift").read_text(), "initial")

    def test_continuous_unconfirmed_changes_are_bounded_and_never_applied(self):
        self.tasks = self.tasks[:1]
        self.launch()
        calls = []
        def ask(root, agent, prompt, *args, live):
            calls.append(live.checking)
            live.revision = str(len(calls))
            live.updates = [{"id":len(calls),"kind":"reply","text":"New decision"}]
            return json.dumps({"summary":"OK","files":[{"path":"Parser.swift","content":"stale"}]})
        parallel.run_next(self.root, ask)
        self.assertEqual(calls, [False, True, True])
        self.assertEqual(self.db.execute("SELECT status FROM parallel_steps").fetchone()[0], "failed")
        self.assertIsNone(self.db.execute("SELECT candidate FROM parallel_files").fetchone()[0])

    def test_review_can_confirm_a_valid_proposal_without_rewriting_it(self):
        self.tasks = self.tasks[:1]
        self.launch()
        def ask(root, agent, prompt, *args, live):
            if live.checking:
                return '{"confirmed":true}'
            live.revision = "late"
            live.updates = [{"id":3,"kind":"reply","text":"Keep accents"}]
            return json.dumps({"summary":"Ready","files":[{"path":"Parser.swift","content":"Résumé"}]})
        parallel.run_next(self.root, ask)
        self.assertEqual(self.db.execute("SELECT candidate FROM parallel_files").fetchone()[0], "Résumé")
        self.assertEqual(self.db.execute("SELECT status FROM parallel_steps").fetchone()[0], "ready")

    def test_restart_resumes_only_interrupted_reservations_once(self):
        self.launch()
        stopping = threading.Event()
        def interrupted(root, agent, prompt, *args, live):
            if agent == "Claude Code":
                stopping.set()
                raise RuntimeError("Closing Cue")
            return json.dumps({"summary":"Tests","files":[{"path":"Tests.swift","content":"tests"}]})
        parallel.run_next(self.root, interrupted, stopping)
        with self.db:
            parallel.recover_interrupted(self.db)
        self.assertEqual(self.db.execute("SELECT id,status,resumes FROM parallel_steps ORDER BY id").fetchall(),
                         [(1, "queued", 1), (2, "ready", 0)])
        parallel.run_next(self.root, interrupted, stopping)
        with self.db:
            parallel.recover_interrupted(self.db)
        self.assertEqual(self.db.execute("SELECT id,status FROM parallel_steps ORDER BY id").fetchall(),
                         [(1, "failed"), (2, "ready")])
        self.assertEqual(self.db.execute("SELECT candidate FROM parallel_files WHERE job=2").fetchone()[0], "tests")

    def test_single_failure_preserves_other_result(self):
        self.tasks[1]["files"] = []
        self.launch()
        def ask(root, agent, *args, live):
            if agent == "Claude Code":
                return json.dumps({"summary":"erreur","files":[{"path":"autre","content":"non autorisé"}]})
            return json.dumps({"summary":"Analyse terminée","files":[]})
        parallel.run_next(self.root,ask)
        self.assertEqual(self.db.execute("SELECT status FROM parallel_steps ORDER BY id").fetchall(),
                         [("failed",),("completed",)])
        self.assertEqual([s["status"] for s in json.loads(plan.current(self.db,str(self.project),"fil")[1])],
                         ["todo","done"])
