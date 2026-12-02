import json
import sqlite3
import tempfile
import threading
import unittest
from pathlib import Path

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
        def ask(root, agent, prompt, *args):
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
        apply(2,"Tests.swift")
        apply(2,"Tests.swift")
        self.assertEqual((self.project / "Tests.swift").read_text(),"candidate")
        self.assertEqual((self.project / "Parser.swift").read_text(),"modifié ailleurs")
        self.assertEqual(json.loads(plan.current(self.db,str(self.project),"fil")[1])[1]["status"],"done")

    def test_single_failure_preserves_other_result(self):
        self.tasks[1]["files"] = []
        self.launch()
        def ask(root, agent, *args):
            if agent == "Claude Code":
                return json.dumps({"summary":"erreur","files":[{"path":"autre","content":"non autorisé"}]})
            return json.dumps({"summary":"Analyse terminée","files":[]})
        parallel.run_next(self.root,ask)
        self.assertEqual(self.db.execute("SELECT status FROM parallel_steps ORDER BY id").fetchall(),
                         [("failed",),("completed",)])
        self.assertEqual([s["status"] for s in json.loads(plan.current(self.db,str(self.project),"fil")[1])],
                         ["todo","done"])
