"""Opt-in real CLI test. Uses Claude Code, DeepSeek via OpenCode and Codex quota."""
from contextlib import closing
import json
import os
from pathlib import Path
import sqlite3
import sys
import tempfile
from unittest.mock import patch

os.environ["CUE_LANGUAGE"] = "en"
sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "Relay"))
import mailbox_relay as relay
import runtime_events as runtime
from planning import parallel_steps, step_assignments


def verify(db, activity, project):
    agents = ["claude", "deepseek", "codex"]
    relay.prepare_project(db, project, agents)
    thread = "team"
    def send(agent, body):
        request = relay.publish_mail(db, project, relay.USER, [agent], body, thread=thread,
                                     topic="mac-chat-address-" + agent, intent="task")
        relay.handle_chat(db, {"cursor": request - 1, "target": request}, relay.ROOT / "job.json", project, {})
        latest = step_assignments.current(activity, project, thread)
        assert latest, f"{agent} did not save a plan"
        revision, raw = latest
        steps = json.loads(raw)
        print(agent, "revision", revision, "steps", len(steps), flush=True)
        return steps

    first = send("claude", "Create a shared checklist with one unassigned task titled Calculate 17 + 25. "
                           "Only save the plan. Do not start work.")
    assert len(first) == 1
    second = send("deepseek", "Append two new tasks to our shared plan and save it. "
                              "Calculate 3 times 7 and Calculate 100 minus 33. Leave all three unassigned. "
                              "Only update the plan. Do not perform the calculations.")
    assert len(second) == 3 and second[0] == first[0]
    send("codex", "Start all three independent steps of the shared plan in parallel now. "
                  "Use automatic distribution between all three participants. Each task is analysis only, "
                  "no files, and should report its numeric result. Confirm once queued.")
    assert parallel_steps.run_next(relay.ROOT, runtime.ask)
    rows = activity.execute("SELECT agent,status,summary FROM parallel_steps ORDER BY id").fetchall()
    print([(a, s, detail[:160] if s == "failed" else "") for a, s, detail in rows], flush=True)
    assert {row[0] for row in rows} == {relay.NAMES[a] for a in agents}
    assert all(status == "completed" and expected in summary
               for (_, status, summary), expected in zip(rows, ["42", "21", "67"], strict=True))
    revision, raw = step_assignments.current(activity, project, thread)
    assert all(step["status"] == "done" for step in json.loads(raw))
    print("All tasks verified, revision", revision)


if __name__ == "__main__":
    with tempfile.TemporaryDirectory() as folder, patch.object(runtime, "response_guides", return_value=[]), \
            patch.object(relay, "notify"):
        relay.ROOT = Path(folder).resolve()
        relay.MAILBOX = relay.ROOT / "mailbox.sqlite3"
        relay.SETTINGS = relay.ROOT / "models.json"
        project = relay.ROOT / "sample"
        project.mkdir()
        with closing(relay.open_mailbox()) as db, closing(sqlite3.connect(relay.ROOT / "runtime.sqlite3")) as activity:
            runtime.prepare(activity)
            verify(db, activity, project)
