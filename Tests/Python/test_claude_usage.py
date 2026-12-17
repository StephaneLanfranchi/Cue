"""Coverage for Claude plan limits, context readings and the session column of the turn journal."""
from localization import tr
from contextlib import closing
import json
from pathlib import Path
import sqlite3
import tempfile
import unittest
from unittest.mock import patch
from uuid import uuid4

from agents import account_status
import runtime_events

SESSION = str(uuid4())


class ExternalTaskTests(unittest.TestCase):
    def test_project_sessions_exclude_nested_projects_and_reflect_latest_state(self):
        project = Path("/workspace")
        session = {"id": SESSION, "sessionId": SESSION, "cwd": str(project),
                   "kind": "background", "state": "working", "startedAt": 1000}
        child = dict(session, id="other", cwd=str(project / "other"))
        with tempfile.TemporaryDirectory() as folder, patch.dict("os.environ", CLAUDE_CONFIG_DIR=folder), \
                patch.object(account_status.subprocess, "run") as run:
            tasks = Path(folder) / "tasks" / SESSION
            tasks.mkdir(parents=True)
            (tasks / "1.json").write_text(json.dumps({"status": "in_progress", "subject": "Relecture"}))
            for state, expected in [("working", "running"), ("blocked", "blocked"), ("done", "completed")]:
                run.return_value.stdout = json.dumps([dict(session, state=state), child])
                rows = account_status.claude_sessions(project)
                self.assertEqual([row["id"] for row in rows], ["claude-" + SESSION])
                self.assertEqual(rows[0]["status"], expected)
                self.assertEqual(len(rows[0]["tasks"]), 0 if state == "done" else 1)

    def test_reads_only_the_sessions_running_tasks(self):
        with tempfile.TemporaryDirectory() as folder, patch.dict("os.environ", CLAUDE_CONFIG_DIR=folder):
            root = Path(folder) / "tasks" / SESSION
            root.mkdir(parents=True)
            for number, status in enumerate(["completed", "in_progress", "pending"]):
                (root / f"{number}.json").write_text(json.dumps({"status": status, "subject": "Relecture"}))
            self.assertEqual([t["id"] for t in account_status.claude_current_tasks(SESSION)], ["1"])
            self.assertEqual(account_status.claude_current_tasks("../"), [])


class PlanLimitTests(unittest.TestCase):
    def test_rows_and_extra_usage(self):
        result = account_status.plan_limits({
            "subscription_type": "max", "rate_limits_available": True,
            "rate_limits": {
                "limits": [
                    {"kind": "session", "percent": 43, "resets_at": "2026-11-29T17:29:59+00:00"},
                    {"kind": "weekly_scoped", "percent": 0, "resets_at": None,
                     "scope": {"model": {"display_name": "Fable"}}},
                ],
                "extra_usage": {"is_enabled": False, "monthly_limit": 10000, "used_credits": 710,
                                "currency": "EUR", "decimal_places": 2},
            }})
        self.assertEqual(result["plan"], "max")
        self.assertTrue(result["available"])
        self.assertEqual([w["bucket"] for w in result["windows"]], [tr("5 hours"), tr("7 days · {0}").format("Fable")])
        self.assertEqual(result["windows"][0]["reset"], 1795973399.0)
        self.assertIsNone(result["windows"][1]["reset"])
        self.assertEqual(result["extra"], {"enabled": False, "used": 7.1, "limit": 100.0, "currency": "EUR"})

    def test_missing_limits(self):
        self.assertEqual(account_status.plan_limits({}),
                         {"plan": None, "available": False, "windows": [], "extra": None})


class ContextTests(unittest.TestCase):
    def test_keeps_used_categories_by_size(self):
        result = account_status.context_breakdown({
            "totalTokens": 14619, "maxTokens": 1000000, "model": "claude-opus-5-5",
            "autoCompactThreshold": 967000, "isAutoCompactEnabled": True,
            "categories": [
                {"id": "system_prompt", "name": "System prompt", "tokens": 2469, "kind": "used"},
                {"id": "free_space", "name": "Free space", "tokens": 952381, "kind": "free"},
                {"id": "system_tools", "name": "System tools", "tokens": 5873, "kind": "used"},
            ]})
        self.assertEqual([c["id"] for c in result["categories"]], ["system_tools", "system_prompt"])
        self.assertEqual((result["used"], result["window"], result["threshold"]), (14619, 1000000, 967000))

    def test_threshold_hidden_when_auto_compact_is_off(self):
        result = account_status.context_breakdown({"totalTokens": 1, "maxTokens": 2,
                                                   "autoCompactThreshold": 1, "isAutoCompactEnabled": False})
        self.assertIsNone(result["threshold"])

    def test_rejects_incomplete_reading(self):
        with self.assertRaises(ValueError):
            account_status.context_breakdown({"totalTokens": 10, "maxTokens": 0})


class ClaudeUsageTests(unittest.TestCase):
    def setUp(self):
        self.db = self.enterContext(closing(sqlite3.connect(":memory:")))
        runtime_events.prepare(self.db)
        self.turn = runtime_events.Turn(self.db, "Claude Code")
        self.turn.start(Path("/project"), 1, "", False, "verify")

    def counts(self):
        return self.db.execute("""SELECT input_tokens,output_tokens,cached_tokens,cache_write_tokens
                                FROM turns WHERE id=?""", (self.turn.id,)).fetchone()

    def test_two_results_from_one_live_session(self):
        # Per-result usage from the release verification, before and after the live correction.
        for inputs, reads, writes, outputs in [(8, 58941, 19891, 636), (6, 40380, 802, 291)]:
            usage = dict(input_tokens=inputs, cache_read_input_tokens=reads,
                         cache_creation_input_tokens=writes, output_tokens=outputs)
            self.turn.consume(json.dumps(dict(type="result", subtype="success", session_id=SESSION, usage=usage)))
        self.assertEqual(self.counts(), (120028, 927, 99321, 20693))

    def test_previews_replace_only_the_pending_portion_of_the_total(self):
        self.turn.observe_event(dict(type="result", subtype="success", usage=dict(input_tokens=11, output_tokens=8)))
        block = dict(type="assistant", message=dict(id="read", usage=dict(input_tokens=5, output_tokens=1)))
        self.turn.observe_event(block)
        self.turn.observe_event(block)
        self.assertEqual(self.counts(), (16, 8, None, None))
        self.turn.observe_event(dict(type="result", subtype="success", usage=dict(input_tokens=7, output_tokens=3)))
        self.assertEqual(self.counts(), (18, 11, None, None))

    def test_replayed_result_is_ignored_even_after_another_reply(self):
        first = dict(type="result", subtype="success", uuid="first", result="draft",
                     usage=dict(input_tokens=12, output_tokens=4))
        second = dict(first, uuid="second", result="corrected")
        for event in (first, second, first):
            self.turn.observe_event(event)
        self.assertEqual(self.counts(), (24, 8, None, None))
        self.assertEqual(self.turn.result["result"], "corrected")

    def test_crash_preserves_prior_results_and_observed_inputs(self):
        self.turn.observe_event(dict(type="result", subtype="success", usage=dict(input_tokens=2, output_tokens=3)))
        self.turn.observe_event(dict(type="assistant", message=dict(id="read",
                                     usage=dict(input_tokens=5, cache_read_input_tokens=20))))
        self.turn.observe_event(dict(type="result", subtype="error_during_execution",
                                     usage=dict(input_tokens=0, output_tokens=0, cache_read_input_tokens=0)))
        self.assertEqual(self.counts(), (27, 3, 20, None))
        self.assertTrue(self.turn.error)

    def test_partial_result_keeps_observed_counts_without_carrying_them_into_next_result(self):
        usage = dict(input_tokens=5, cache_creation_input_tokens=20, output_tokens=1)
        self.turn.observe_event(dict(type="assistant", message=dict(id="read", usage=usage)))
        self.turn.observe_event(dict(type="result", subtype="success",
                                     usage=dict(input_tokens=-1, output_tokens=7, cache_creation_input_tokens=None)))
        self.turn.observe_event(dict(type="result", subtype="success", usage=dict(input_tokens=6, output_tokens=4)))
        self.assertEqual(self.counts(), (31, 11, None, 20))


class JournalTests(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.root = Path(folder.name)

    def test_migrates_journal_written_before_session_ids(self):
        old_schema = runtime_events.SCHEMA.replace(",\n    session_id TEXT", "")
        with closing(sqlite3.connect(self.root / "runtime.sqlite3", isolation_level=None)) as db:
            db.execute(old_schema)
            db.execute("""INSERT INTO turns(id,project,agent,receipt,started,updated,status,owner_pid,prompt_hash)
                          VALUES('a','/p','Claude Code',0,1,1,'completed',1,'h')""")
            runtime_events.prepare(db)
            runtime_events.prepare(db)
            columns = [row[1] for row in db.execute("PRAGMA table_info(turns)")]
            self.assertIn("session_id", columns)
            self.assertEqual(db.execute("SELECT count(*) FROM turns").fetchone()[0], 1)

    def test_records_session_and_finds_latest_reply(self):
        with closing(sqlite3.connect(self.root / "runtime.sqlite3", isolation_level=None)) as db:
            runtime_events.prepare(db)
            turn = runtime_events.Turn(db, "Claude Code")
            turn.start(Path("/project"), 7, "", False, "prompt")
            turn.consume(json.dumps({"type": "system", "subtype": "init", "session_id": SESSION,
                                     "model": "claude-opus-5-5"}))
            turn.update(status="completed")
            receipt = runtime_events.Turn(db, "Claude Code")
            receipt.start(Path("/project"), 7, "", True, "receipt")
            receipt.update(status="completed", session_id="00000000-0000-0000-0000-000000000000")
        with patch.object(account_status, "ROOT", self.root):
            self.assertEqual(account_status.reply_session(Path("/project"), [6, 7], "Claude Code"), SESSION)
            self.assertIsNone(account_status.reply_session(Path("/project"), [8], "Claude Code"))
            self.assertIsNone(account_status.reply_session(Path("/other"), [7], "Claude Code"))

    def test_missing_journal_has_no_session(self):
        with patch.object(account_status, "ROOT", self.root):
            self.assertIsNone(account_status.reply_session(Path("/project"), [1], "Claude Code"))

    def test_codex_uses_last_context_for_the_addressed_turn(self):
        project = Path("/project")
        with closing(sqlite3.connect(self.root / "runtime.sqlite3", isolation_level=None)) as db:
            runtime_events.prepare(db)
            turn = runtime_events.Turn(db, "Codex")
            turn.start(project, 4, "", False, "prompt")
            turn.consume(json.dumps({"type": "thread.started", "thread_id": SESSION}))
            turn.update(status="completed")
        folder = self.root / "sessions/2026/11/29"
        folder.mkdir(parents=True)
        log = folder / f"rollout-2026-11-29-{SESSION}.jsonl"
        events = [{"type": "event_msg", "payload": {"type": "token_count", "info": {
            "last_token_usage": {"total_tokens": used}, "total_token_usage": {"total_tokens": 9000},
            "model_context_window": window}}} for used, window in [(500, 2000), (300, 2000), (111, 0)]]
        log.write_text("\n".join(map(json.dumps, events)))
        with patch.object(account_status, "ROOT", self.root), patch.dict("os.environ", CODEX_HOME=str(self.root)):
            self.assertEqual(account_status.codex_context(project, [4]), {"used": 300, "window": 2000})
            self.assertIsNone(account_status.codex_context(project, [5]))
            self.assertIsNone(account_status.codex_context(Path("/other"), [4]))


if __name__ == "__main__":
    unittest.main()
