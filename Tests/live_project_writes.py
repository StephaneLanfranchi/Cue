"""Opt-in test. Uses Claude Code and Codex quota and edits a disposable release note."""
from contextlib import closing
import io
import json
import os
from pathlib import Path
import secrets
import sqlite3
import sys
import tempfile
import time
from unittest.mock import patch

os.environ["CUE_LANGUAGE"] = "en"
sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "Relay"))
import mailbox_relay as relay
import runtime_events as runtime
from planning import parallel_steps as parallel, step_assignments as plan


def verify(db, activity):
    root = relay.ROOT
    project = root / "example"
    project.mkdir()
    note = project / "release.txt"
    note.write_text("Release\n")
    relay.prepare_project(db, project, ["claude", "codex"])
    label = secrets.token_hex(6)
    source = relay.publish_mail(db, project, relay.USER, ["codex"], "The approved label is " + label,
                                thread="decision", topic="mac-chat-address-codex", intent="reply")
    lane = root / "project-1.chat.json"
    relay.save({"cursor": source}, lane)
    ref = dict(title="Release decision", location=relay.discussion_location(*relay.discussion_address(db, source)),
               sourceMessageID=source, scope="conversation", text="You — The approved label is " + label)
    for agent, thread, instruction, refs in (
        ("codex", "prepare", "Append the approved label from “Release decision” on its own line.", [ref]),
        ("claude", "verify", "Append the word VERIFIED on its own line.", []),
    ):
        payload = dict(project=str(project), thread=thread, mode="address-" + agent, references=json.dumps(refs),
                       body="Read and edit only release.txt in this directory. " + instruction +
                       " Preserve existing lines. No delegation or other files. Confirm briefly.")
        with patch.object(sys, "stdin", io.StringIO(json.dumps(payload))):
            relay.app_command(db, "--send-chat")

    workers = relay.ChatWorkers()
    try:
        workers.schedule(db, lane, project, {})
        last = json.loads(lane.read_text())["cursor"]
        assert json.loads(lane.with_suffix(f".waiting-{last}.json").read_text())["queued"]
        print("Claude queued behind Codex in a different thread")
        deadline = time.monotonic() + 180
        while list(root.glob("*.waiting-*.json")):
            if time.monotonic() > deadline:
                raise TimeoutError("Editing turns did not finish")
            time.sleep(0.25)
            workers.schedule(db, lane, project, {})
    finally:
        workers.close()
    turns = activity.execute("SELECT agent,started,updated,status FROM turns ORDER BY started").fetchall()
    assert [row[0] for row in turns] == ["Codex", "Claude Code"] and all(row[3] == "completed" for row in turns), turns
    assert turns[0][2] <= turns[1][1]
    assert note.read_text().splitlines() == ["Release", label, "VERIFIED"]
    print("Both edits preserved, referenced label correct, no overlapping turns")

    activity.execute(plan.SCHEMA)
    steps = [dict(title="Finalize release", status="todo", assignee="Codex")]
    with activity:
        activity.execute("INSERT INTO cue_plan_updates VALUES('base',?,'review','Codex',?,0,1,?,NULL)",
                         (str(project), os.getpid(), json.dumps(steps)))
    task = dict(step=1, files=[note.name], instruction="Preserve all lines and append FINAL on its own line.")
    for attempt in (1, 2):
        request = relay.publish_mail(db, project, relay.USER, ["codex"], task["instruction"],
                                     thread="review", topic="mac-chat-address-codex", intent="task")
        with activity:
            parallel.enqueue(activity, str(project), "review", request, steps, [task], {"Codex": ""})
        assert parallel.run_next(root, runtime.ask)
        job, status = activity.execute("SELECT id,status FROM parallel_steps WHERE request=?", (request,)).fetchone()
        assert status == "ready", status
        data = dict(job=job, project=str(project), thread="review", path=note.name)
        if attempt == 1:
            external = note.read_text().rstrip() + "\nManual edit\n"
            note.write_text(external)
            try:
                parallel.apply(activity, data)
            except ValueError as error:
                assert "changed" in str(error)
            else:
                raise AssertionError("Stale proposal accepted")
            assert note.read_text() == external and not parallel.locked_titles(activity, project, "review")
            print("Stale proposal refused, manual edit intact, reservation released")
        else:
            parallel.apply(activity, data)
            assert note.read_text().splitlines() == external.splitlines() + ["FINAL"]
            assert json.loads(plan.current(activity, project, "review")[1])[0]["status"] == "done"
            print("Fresh proposal applied, manual edit intact, step completed")


if __name__ == "__main__":
    with tempfile.TemporaryDirectory() as directory:
        relay.ROOT = Path(directory).resolve()
        relay.MAILBOX = relay.ROOT / "mailbox.sqlite3"
        relay.SETTINGS = relay.ROOT / "models.json"
        with closing(relay.open_mailbox()) as db, closing(sqlite3.connect(relay.ROOT / "runtime.sqlite3")) as activity:
            runtime.prepare(activity)
            with patch.object(relay, "notify"), patch.object(runtime, "response_guides", return_value=[]):
                verify(db, activity)
