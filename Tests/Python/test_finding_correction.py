import hashlib
import json
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

import finding_correction as fix


class CorrectionTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name).resolve()
        self.folder = self.root / "job"
        self.folder.mkdir()
        self.file = self.root / "Sample.swift"
        self.file.write_text("let value = 1")
        self.finding = patch.object(fix, "finding_for", return_value=(self.root, self.file, "Codex", 1, {}))
        self.finding.start()
        self.addCleanup(self.finding.stop)
        self.state = {"status": "ready", "file": "Sample.swift", "base": fix.digest(self.file.read_bytes()),
                      "candidate": "let value = 2", "candidateHash": hashlib.sha256(b"let value = 2").hexdigest()}

    def apply(self):
        fix.apply(self.folder, self.state, "run", 0)

    def test_apply_and_recover_after_rename(self):
        self.apply()
        self.assertEqual(self.file.read_text(), self.state["candidate"])
        self.state["status"] = "applying"
        self.apply()
        self.assertEqual(json.loads((self.folder / "state.json").read_text())["status"], "applied")

    def test_changed_original_or_candidate_is_never_replaced(self):
        self.file.write_text("other edit")
        with self.assertRaises(ValueError):
            self.apply()
        self.assertEqual(self.file.read_text(), "other edit")
        self.state.update(base=fix.digest(self.file.read_bytes()), candidate="different")
        with self.assertRaises(ValueError):
            self.apply()
        self.assertEqual(self.file.read_text(), "other edit")

    def test_review_and_actual_tests_gate_validation(self):
        data = {"edits": [{"old": "1", "new": "2"}], "tests": [{"name": "Valeur", "expression": "value == 2"}]}
        for passed, approved in [(True, False), (False, True), (True, True)]:
            with self.subTest(passed=passed, approved=approved), patch.object(fix, "agent_json", side_effect=[
                data, {"approved": approved, "comment": "Avis indépendant"}]) as agents, patch.object(
                    fix, "test_versions", return_value=passed):
                state = {}
                fix.prepare(self.folder, state, "run", 0, "")
                self.assertEqual([call.args[0] for call in agents.call_args_list], ["Codex", "Claude Code"])
                self.assertEqual(state["status"], "ready" if passed and approved else "blocked")
                self.assertEqual(self.file.read_text(), "let value = 1")
                if not (passed and approved):
                    with self.assertRaises(ValueError):
                        fix.apply(self.folder, state, "run", 0)

    def test_ambiguous_edit_is_refused(self):
        with self.assertRaises(ValueError):
            fix.propose("a a", {"edits": [{"old": "a", "new": "b"}], "tests": []})
