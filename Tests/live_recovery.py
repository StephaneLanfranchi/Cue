"""Opt-in Claude Code and Codex check. Uses model quota in a disposable project."""
from contextlib import closing
import json
import os
from pathlib import Path
import secrets
import sqlite3
import sys
import tempfile
import threading
import time
from unittest.mock import patch

os.environ["CUE_LANGUAGE"] = "en"
sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "Relay"))
import mailbox_relay as relay
import runtime_events as runtime
from planning import parallel_steps as parallel, step_assignments as plan


def verify(db, activity):
    project = relay.ROOT / "sample"
    project.mkdir()
    agents = ["claude", "codex"]
    relay.prepare_project(db, project, agents)
    request = relay.publish_mail(db, project, relay.USER, agents, "Check both release labels.",
                                 thread="release", topic="mac-chat-group-12", intent="task")
    activity.execute(plan.SCHEMA)
    steps = [dict(title="Label for " + name, status="todo", assignee=relay.NAMES[name]) for name in agents]
    with activity:
        activity.execute("INSERT INTO cue_plan_updates VALUES('base',?,'release','Codex',?,0,1,?,NULL)",
                         (str(project), os.getpid(), json.dumps(steps)))
        tasks = [dict(step=i, instruction="Report only the current release label in summary. "
                      "It is DRAFT unless changed by the user. No tools or files.", files=[]) for i in (1, 2)]
        parallel.enqueue(activity, str(project), "release", request, steps, tasks, {s["assignee"]: "" for s in steps})
        # Reproduce the durable state left by an interrupted application session.
        activity.execute("UPDATE parallel_steps SET status='running'")

    label = secrets.token_hex(6)
    def correct():
        with closing(relay.open_mailbox()) as mailbox:
            relay.publish_mail(mailbox, project, relay.USER, agents,
                               "Correction for both agents. The final release label is " + label,
                               thread="release", topic="mac-chat-group-12", intent="reply")

    # Deliver the real mailbox message after both CLIs return, just before the final channel refresh.
    barrier = threading.Barrier(2, action=correct, timeout=120)
    invoke = runtime.invoke
    def deliver_late(root, turn, *args, **kwargs):
        answer = invoke(root, turn, *args, **kwargs)
        if not turn.live.checking:
            assert "DRAFT" in answer and label not in answer
            barrier.wait()
        return answer

    with patch.object(runtime, "invoke", side_effect=deliver_late), patch.object(runtime, "response_guides", return_value=[]):
        stop = parallel.start_workers(relay.ROOT)
        try:
            deadline = time.monotonic() + 240
            while activity.execute("SELECT 1 FROM parallel_steps WHERE status IN ('queued','running')").fetchone():
                if time.monotonic() > deadline:
                    raise TimeoutError("Recovery did not finish")
                time.sleep(0.2)
        finally:
            stop()
    jobs = activity.execute("SELECT agent,status,resumes,summary FROM parallel_steps").fetchall()
    for agent, status, resumes, summary in jobs:
        print(agent, status, "resumes", resumes, "corrected", label in summary)
    assert len(jobs) == 2 and all(status == "completed" and resumes == 1 and label in summary
                                  for _, status, resumes, summary in jobs)
    assert all(step["status"] == "done" for step in json.loads(plan.current(activity, project, "release")[1]))


if __name__ == "__main__":
    with tempfile.TemporaryDirectory() as directory:
        relay.ROOT = Path(directory).resolve()
        relay.MAILBOX = relay.ROOT / "mailbox.sqlite3"
        with closing(relay.open_mailbox()) as db, closing(sqlite3.connect(relay.ROOT / "runtime.sqlite3")) as activity:
            runtime.prepare(activity)
            verify(db, activity)
