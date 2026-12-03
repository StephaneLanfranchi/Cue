"""A report is scoped to one active turn and a later call replaces its outcomes."""
import json
from pathlib import Path
import sqlite3
import unittest

from reviews import review_findings
import runtime_events


class SkillReportTests(unittest.TestCase):
    def setUp(self):
        self.db = sqlite3.connect(":memory:", isolation_level=None)
        self.addCleanup(self.db.close)
        runtime_events.prepare(self.db)
        self.turn = runtime_events.Turn(self.db, "Claude Code")
        self.turn.start(Path("/example"), 42, "", False, "review")
        self.db.execute("INSERT INTO skill_runs VALUES(?,?,1,NULL)", (self.turn.id, "code-quality"))
        self.report = {"level": "low", "findings": [{"file": "Example.swift", "line": 3, "short_summary": "Force unwrap",
                       "summary": "Une chaîne vide provoque un plantage.", "failure_scenario": "Utiliser guard let.",
                       "category": "force-unwrap", "verdict": "CONFIRMED"}]}

    def stored(self):
        return self.db.execute("SELECT report FROM skill_runs WHERE turn_id=?", (self.turn.id,)).fetchone()[0]

    def test_empty_report_is_distinct_from_missing(self):
        self.assertIsNone(self.stored())
        report = {"level": "low", "findings": []}
        review_findings.publish(self.db, self.turn.id, report)
        self.assertEqual(json.loads(self.stored()), report)

    def test_republish_updates_outcome_and_invalid_calls_preserve_it(self):
        review_findings.publish(self.db, self.turn.id, self.report)
        self.report["findings"][0]["outcome"] = "fixed"
        review_findings.publish(self.db, self.turn.id, self.report)
        saved = self.stored()
        self.assertEqual(json.loads(saved), self.report)
        for key, value in [("line", 0), ("file", "../outside.swift"), ("outcome", "unknown")]:
            invalid = {"level": "low", "findings": [self.report["findings"][0] | {key: value}]}
            with self.assertRaises(ValueError):
                review_findings.publish(self.db, self.turn.id, invalid)
            self.assertEqual(self.stored(), saved)

    def test_closed_and_other_turns_cannot_replace_the_report(self):
        for turn in ["unrelated", self.turn.id]:
            self.turn.update(status="completed")
            with self.assertRaises(ValueError):
                review_findings.publish(self.db, turn, self.report)
        self.assertIsNone(self.stored())

    def test_native_review_compact_format_and_no_findings(self):
        cwd = Path("/demo")
        convert = lambda text: review_findings.native_text_report(text, cwd, "low Example.swift")
        row = convert('1. `/demo/Example.swift:8`: Conversion invalide. Risque de plantage.')["findings"][0]
        self.assertEqual((row["file"], row["line"], row["verdict"]), ("Example.swift", 8, "REPORTED"))
        self.assertEqual(convert("(none)")["findings"], [])
        self.assertIsNone(convert("Unable to read diff."))
        self.assertIsNone(convert("Outside: /tmp/file"))
        self.assertIsNone(convert("/outside/Example.swift:8 — Constat"))

    def test_child_agent_structured_output_requires_successful_tool_result(self):
        args = {"message": "Relecture terminée", "report": self.report}
        call = {"type": "tool_use", "name": "StructuredOutput", "input": args, "id": "tool"}
        self.turn.claude_tool(call, {})
        self.turn.claude_tool({"type": "tool_result", "tool_use_id": "tool", "is_error": True}, {})
        self.assertIsNone(self.turn.structured_output)
        self.turn.claude_tool(call, {})
        self.turn.claude_tool({"type": "tool_result", "tool_use_id": "tool"}, {})
        self.assertEqual(review_findings.record_output(self.db, self.turn.id, self.turn.structured_output), args["message"])
        self.assertEqual(json.loads(self.stored()), self.report)

    def test_native_command_targets(self):
        from relay import review_arguments
        self.assertEqual(review_arguments("@claude /code-review low Foo.swift"), "low Foo.swift")
        self.assertEqual(review_arguments("Foo.swift"), "high Foo.swift")
        for value in ["/code-review ultra", "/code-review --fix", "--comment", "high --post"]:
            with self.assertRaises(ValueError):
                review_arguments(value)

    def test_claude_skill_evidence_requires_a_successful_tool_result(self):
        skill = {"type": "tool_use", "name": "Skill", "input": {"skill": "controle-ambre"}, "id": "tool1"}
        read = {"type": "tool_use", "name": "Read", "input": {"file_path": "/example/.claude/skills/ambre/SKILL.md"}, "id": "tool2"}
        for call in [skill, read]:
            self.turn.claude_tool(call, {})
            self.turn.claude_tool({"type": "tool_result", "tool_use_id": call["id"], "is_error": True}, {})
        self.assertEqual(self.db.execute("SELECT * FROM skill_observations").fetchall(), [])
        for call in [skill, read, read]:
            self.turn.claude_tool(call, {})
            self.turn.claude_tool({"type": "tool_result", "tool_use_id": call["id"]}, {})
        self.assertEqual(self.db.execute("SELECT skill,evidence,scope FROM skill_observations ORDER BY skill").fetchall(),
                         [("ambre", "read", "project"), ("controle-ambre", "invoked", "")])

    def test_codex_tracks_confirmed_reads_and_never_uses_signatures(self):
        turn = runtime_events.Turn(self.db, "Codex")
        turn.start(Path("/example"), 43, "", False, "test")
        path = ".agents/skills/controle-jade/SKILL.md"
        def finish(command, code=0):
            item = {"type": "command_execution", "id": "cmd"}
            turn.codex_event({"type": "item.started", "item": item | {"command": command}})
            turn.codex_event({"type": "item.completed", "item": item | {"exit_code": code}})
        for command in ["echo " + path, "false && cat " + path, "cat " + path + " || true", "cat /tmp/other.md",
                        "cat #" + path, "head -n 0 " + path]:
            finish(command)
        finish("cat " + path, 1)
        turn.codex_event({"type": "item.completed", "item": {"id": "msg", "type": "agent_message", "text": "JADE-284"}})
        self.assertEqual(self.db.execute("SELECT * FROM skill_observations").fetchall(), [])
        finish("/bin/zsh -lc 'rtk proxy cat " + path + "'")
        turn.codex_event({"type": "item.completed", "item": {"type": "command_execution", "id": "cmd2",
                          "command_actions": [{"type": "read", "path": path}], "exit_code": 0}})
        self.assertEqual(self.db.execute("SELECT skill,evidence,scope FROM skill_observations").fetchall(),
                         [("controle-jade", "read", "project")])

    def test_codex_grouped_reads_require_success_or_corroborating_output(self):
        import tempfile
        with tempfile.TemporaryDirectory() as root:
            project = Path(root)
            skill = ".agents/skills/controle-jade/SKILL.md"
            path = project / skill
            path.parent.mkdir(parents=True)
            content = "---\nname: controle-jade\n---\nRead the lot and sign the result.\n"
            path.write_text(content)
            turn = runtime_events.Turn(self.db, "Codex")
            turn.start(project, 44, "", False, "check")
            loop = f'cat {skill}; for f in AGENTS.md CLAUDE.md; do if test -f "$f"; then cat "$f"; fi; done'

            def observed(command, output="", code=0):
                self.db.execute("DELETE FROM skill_observations")
                turn.codex_event({"type": "item.completed", "item": {
                    "type": "command_execution", "id": "read", "command": command,
                    "aggregated_output": output, "exit_code": code}})
                return self.db.execute("SELECT skill FROM skill_observations").fetchall()

            for command in [f"cat observations.txt {skill}", f"cat {skill} observations.txt",
                            f"cat observations.txt && cat {skill}", f"cat observations.txt; cat {skill}"]:
                with self.subTest(command=command):
                    self.assertEqual(observed(command), [("controle-jade",)])
            self.assertEqual(observed(loop, content + "more instructions"), [("controle-jade",)])
            for command in [f"echo 'cat {skill}'", f"false && cat {skill}", f"cd elsewhere; cat {skill}",
                            f"cat {skill} || true", f"if false; then cat {skill}; fi"]:
                self.assertEqual(observed(command, content), [])
            self.assertEqual(observed(loop, "cat: file unavailable"), [])
            self.assertEqual(observed(f"cat {skill} observations.txt", content, 1), [])
