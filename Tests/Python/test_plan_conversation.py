"""Plan collaboration across the native and ACP clients."""
from concurrent.futures import ThreadPoolExecutor
from contextlib import closing
import json
import sqlite3
import threading

from agents.catalog import BY_NAME
from discussions.live import LiveDiscussion
import mailbox_relay as relay
from planning import parallel_steps as parallel, step_assignments as plan
import runtime_events as runtime
from test_live_discussion import LiveDiscussionCase


class PlanConversationTests(LiveDiscussionCase):
    def turn(self, name, thread="A", roster=None):
        turn = runtime.Turn(self.activity, name)
        turn.start(self.root, self.request, "", False, name + thread)
        plan.bind(self.activity, turn, thread, roster or dict.fromkeys(BY_NAME, ""))
        return turn

    def execute(self, turn, name, thread="A", **args):
        reply = plan.call(self.activity, turn.id, thread, name, args)
        return json.loads(reply["content"][0]["text"])

    def update(self, turn, revision, titles=(), changes=()):
        return self.execute(turn, "UpdateSharedPlan", revision=revision, add=list(titles), changes=list(changes))

    def test_every_agent_can_append_and_complete_its_own_work(self):
        for i, agent in enumerate(BY_NAME):
            turn = self.turn(agent)
            revision = self.execute(turn, "ReadSharedPlan")["revision"]
            self.assertEqual(revision, i*2)
            result = self.update(turn, revision, [agent], [{"step": i+1, "status": "doing"}])
            self.assertEqual(result["steps"][-1]["assignee"], agent)
            self.update(turn, revision+1, changes=[{"step": i+1, "status": "done"}])
        self.assertTrue(all(s["status"] == "done" for s in self.execute(turn, "ReadSharedPlan")["steps"]))

    def test_only_invited_agents_and_only_this_thread(self):
        self.send("Invite", "deepseek")
        self.send("Other thread", "grok", "B")
        roster = relay.plan_roster(self.db, self.root, "A", ["codex"], {"DeepSeek": "deepseek/test"})
        self.assertEqual(roster, {"DeepSeek": "deepseek/test", "Codex": ""})
        turn = self.turn("Codex", roster=roster)
        self.update(turn, 0, ["Check"])
        with self.assertRaises(ValueError):
            self.execute(turn, "ReadSharedPlan", "B")
        with self.assertRaises(ValueError):
            self.execute(turn, "AssignPlanSteps", revision=1, assignments=[{"step": 1, "agent": "Grok"}])
        self.execute(turn, "AssignPlanSteps", revision=1, assignments=[{"step": 1, "agent": "DeepSeek"}])
        with self.assertRaises(ValueError):
            self.update(turn, 2, ["Rollback"], [{"step": 1, "status": "done"}])
        self.assertEqual(plan.current(self.activity, self.root, "A")[0], 2)

    def test_active_agent_receives_foreign_revisions_without_echo_or_cross_thread_updates(self):
        listener = self.turn("Claude Code")
        writer = self.turn("Gemini")
        live = listener.live = LiveDiscussion(lambda: [], thread="A")
        with live.channel(listener):
            self.update(listener, 0, ["Existing"])
            other = self.turn("Codex", "B")
            self.execute(other, "UpdateSharedPlan", "B", revision=0, add=["Hidden"], changes=[])
            live.refresh(force=True)
            self.assertFalse(live.unread)
            self.update(writer, 1, ["Verify"])
            live.refresh(force=True)
            channel = runtime.ClaudeInput(listener)
            channel.push()
            payload = json.loads(channel.outgoing)
            self.assertIn("Verify", str(payload))
            self.assertNotIn("Hidden", str(payload))
            channel.receive(payload)
            self.assertFalse(live.unread)
            self.update(writer, 2, changes=[{"step": 2, "status": "doing"}])
            live.refresh(force=True)
            self.assertTrue(live.unread)
            self.assertIn("doing", live.message())

    def test_two_writers_cannot_overwrite_each_other(self):
        barrier = threading.Barrier(2)
        def submit(turn):
            with closing(sqlite3.connect(self.root / "runtime.sqlite3")) as db:
                barrier.wait(timeout=3)
                try:
                    plan.call(db, turn.id, "A", "UpdateSharedPlan", dict(revision=0, add=[turn.agent], changes=[]))
                    return True
                except ValueError:
                    return False
        with ThreadPoolExecutor(2) as pool:
            self.assertEqual(sorted(pool.map(submit, [self.turn("Claude Code"), self.turn("Codex")])), [False, True])
        self.assertEqual(plan.current(self.activity, self.root, "A")[0], 1)

    def test_balanced_execution_queue_is_atomic_and_handles_more_steps_than_agents(self):
        turn = self.turn("OpenCode")
        tasks = [dict(step=i, instruction=f"Check {i}", files=[]) for i in range(1, 10)]
        self.update(turn, 0, [t["instruction"] for t in tasks])
        with self.assertRaises(ValueError):
            self.execute(turn, "StartParallelSteps", revision=1, tasks=tasks + [tasks[0]])
        result = self.execute(turn, "StartParallelSteps", revision=1, tasks=tasks)
        self.assertEqual([x["agent"] for x in result["queued"]], list(BY_NAME) + list(BY_NAME)[:2])
        with self.assertRaises(ValueError):
            self.update(turn, 2, changes=[{"step": 7, "status": "done"}])
        together = threading.Barrier(len(BY_NAME))
        def ask(root, agent, *args, live):
            if together:
                together.wait(timeout=4)
            return json.dumps({"summary": "Verified " + agent, "files": []})
        self.assertTrue(parallel.run_next(self.root, ask))
        together = None
        self.assertTrue(parallel.run_next(self.root, ask))
        self.assertFalse(parallel.run_next(self.root, ask))
        steps = self.execute(turn, "ReadSharedPlan")["steps"]
        self.assertTrue(all(s["status"] == "done" and s["summary"].startswith("Verified") for s in steps))

    def test_acp_actions_stay_in_one_session_and_do_not_escape_to_chat(self):
        for agent in runtime.ACP_CLIENTS:
            turn = self.turn(agent, agent)
            channel = runtime.ACPInput(turn, self.root, "", plan_thread=agent)
            channel.start("Checklist")
            channel.session = "active"
            channel.advance()
            channel.outgoing.clear()
            channel.chunks.append(channel.plan_prefix + " " + json.dumps({"tool": "UpdateSharedPlan",
                "arguments": {"revision": 0, "add": ["Check"], "changes": []}}))
            channel.receive({"id": channel.sequence, "result": {"stopReason": "end_turn"}})
            self.assertEqual(plan.current(self.activity, self.root, agent)[0], 1)
            followup = json.loads(channel.outgoing)
            self.assertEqual(followup["params"]["sessionId"], "active")
            self.assertIn("Check", str(followup))
            self.assertFalse(channel.done)

    def test_group_members_can_queue_distinct_steps_on_the_same_request(self):
        codex, gemini = self.turn("Codex"), self.turn("Gemini")
        self.update(codex, 0, ["Review", "Test"])
        one = dict(step=1, instruction="Review", files=[])
        two = dict(step=2, instruction="Test", files=[])
        self.execute(codex, "StartParallelSteps", revision=1, tasks=[one])
        result = self.execute(gemini, "StartParallelSteps", revision=2, tasks=[one, two])
        self.assertEqual(len(result["queued"]), 1)
        self.assertEqual(result["queued"][0]["step"], 2)
        self.assertEqual(self.activity.execute("SELECT COUNT(*) FROM parallel_steps").fetchone()[0], 2)

    def test_queue_upgrade_keeps_existing_review_files_and_job_ids(self):
        self.activity.execute("""CREATE TABLE parallel_steps(
            id INTEGER PRIMARY KEY, project TEXT, thread TEXT, request INTEGER, agent TEXT, title TEXT,
            instruction TEXT, model TEXT, status TEXT, summary TEXT, started REAL, ended REAL,
            UNIQUE(project,thread,request,agent))""")
        self.activity.execute("""INSERT INTO parallel_steps VALUES
            (7,'/sample','A',12,'Codex','Read','Review','','ready','Report',1,2)""")
        self.activity.execute("""CREATE TABLE parallel_files(job,path,original,candidate,diff,applied)""")
        self.activity.execute("INSERT INTO parallel_files VALUES(7,'demo','old','new','diff',0)")
        with self.activity:
            self.activity.execute("BEGIN IMMEDIATE")
            parallel.prepare(self.activity)
        self.assertEqual(self.activity.execute("""SELECT status,summary,candidate FROM parallel_steps
            JOIN parallel_files ON job=id WHERE id=7""").fetchone(), ("ready", "Report", "new"))
