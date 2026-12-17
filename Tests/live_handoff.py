"""Opt-in Codex and Claude Code test. Uses model quota and one disposable release note."""
from contextlib import closing
import io
import json
import os
from pathlib import Path
import secrets
import sqlite3
import sys
import tempfile
from unittest.mock import patch

os.environ["CUE_LANGUAGE"] = "en"
sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "Relay"))
import mailbox_relay as relay
import runtime_events as runtime


def verify(db, activity):
    project = relay.ROOT / "sample"
    project.mkdir()
    note = project / "release.txt"
    note.write_text("Release\n")
    relay.prepare_project(db, project, ["claude", "codex"])
    lane = relay.ROOT / "project-1.chat.json"

    def send(thread, mode, body, references=()):
        payload = dict(project=str(project), thread=thread, mode=mode, body=body,
                       references=json.dumps(references))
        with patch.object(sys, "stdin", io.StringIO(json.dumps(payload))):
            relay.app_command(db, "--send-chat")
        return db.execute("SELECT max(id) FROM messages").fetchone()[0]

    def run_pass():
        workers = relay.ChatWorkers()
        try:
            workers.schedule(db, lane, project, {})
        finally:
            workers.close(interrupt=False)
        for path in relay.ROOT.glob("*.waiting-*.json"):
            state = json.loads(path.read_text())
            assert not state.get("error"), state.get("error")

    # Two distinct threads named Release. Use the same labels as Cue's composer.
    refs = []
    first, second = secrets.token_hex(6), secrets.token_hex(6)
    for thread, title, label in [("one", "Release", first), ("two", "Release (2)", second)]:
        source = relay.publish_mail(db, project, relay.USER, ["codex"], "Label " + label, subject="Release",
                                    thread=thread, topic="mac-chat-address-codex", intent="reply")
        refs.append(dict(location=relay.discussion_location(*relay.discussion_address(db, source)),
                         sourceMessageID=source, scope="conversation", title=title, text="You — Label " + label))
    relay.save({"cursor": source}, lane)
    handoff = send("review", "group-claude+codex",
                   "@Codex Report only the last six characters of the label in “Release”. No tools or files. "
                   "Then once approved @Claude Read and edit only release.txt. Append only the 12 hexadecimal "
                   "characters following the word Label in “Release (2)” on their own line. Omit the word Label "
                   "and any spaces. Keep all existing lines. No delegation. Reply only Done.", refs)
    with patch.object(relay, "ask", wraps=relay.ask) as initial:
        run_pass()
    initial_prompt = initial.call_args.args[1]
    assert first in initial_prompt and second not in initial_prompt
    question, = activity.execute("SELECT turn_id FROM chat_questions WHERE response IS NULL").fetchone()
    answer, = activity.execute("SELECT answer FROM turns WHERE request_id=? AND agent='Codex'", (handoff,)).fetchone()
    assert first[-6:] in answer and first not in answer
    print("Codex read the first reference. Claude is waiting for approval.")

    edit = send("notes", "address-codex", "Append exactly one line CHECKED to release.txt. Keep existing lines. "
                "Only read and edit this file. No delegation. Confirm briefly.")
    save = relay.save

    def interrupt(state, path):
        if state.get("target") == edit and state.get("draft"):
            raise SystemExit  # Simulate termination after the turn committed and before saving the mail draft.
        save(state, path)

    with patch.object(relay, "save", side_effect=interrupt) as checkpoint:
        run_pass()
    assert any(call.args[0].get("draft") for call in checkpoint.call_args_list)
    assert note.read_text().splitlines() == ["Release", "CHECKED"]
    assert not relay.message(db, relay.CODEX, relay.USER, "json_extract(m.archive_metadata_json,'$.reply_to')=?",
                             (edit,), project)
    print("Independent edit completed during approval. Interrupted before publication.")
    send("notes", "address-claude", "Acknowledge this status update in one word. Do not use tools or edit files.")
    run_pass()
    assert activity.execute("SELECT status FROM turns WHERE request_id=?", (edit,)).fetchall() == [("completed",)]
    assert db.execute("SELECT count(*) FROM messages WHERE json_extract(archive_metadata_json,'$.reply_to')=?",
                      (edit,)).fetchone() == (1,)
    print("Restart with changed history produced one Codex turn and one published reply.")

    with activity:
        relay.inline_questions.respond(activity, project, handoff, question, "0", "")
    with patch.object(relay, "ask", wraps=relay.ask) as approved:
        run_pass()
    assert approved.call_count == 1 and approved.call_args.args[0] == "claude"
    assert approved.call_args.kwargs["project_edits"]
    approved_prompt = approved.call_args.args[1]
    assert second in approved_prompt and first not in approved_prompt
    print("Claude received only the second reference and had edit access.")
    assert not list(relay.ROOT.glob("*.waiting-*.json"))
    actual = note.read_text().splitlines()
    expected = ["Release", "CHECKED", second]
    if actual != expected:
        result = activity.execute("SELECT status,answer,tasks FROM turns WHERE request_id=? AND agent='Claude Code'",
                                  (handoff,)).fetchall()
        raise AssertionError((expected, actual, result))
    for agent, own, other in [("codex", first, second), ("claude", second, first)]:
        history = relay.shared_messages(db, project, "review", 999, agent=agent)
        snapshot = next(row["quoted_context"] for row in history if row["id"] == handoff)
        assert own in snapshot and other not in snapshot
    print("Approved Claude edit preserved the Codex line. Reference histories stayed separate.")


if __name__ == "__main__":
    with tempfile.TemporaryDirectory() as directory:
        relay.ROOT = Path(directory).resolve()
        relay.MAILBOX = relay.ROOT / "mailbox.sqlite3"
        relay.SETTINGS = relay.ROOT / "models.json"
        with closing(relay.open_mailbox()) as db, closing(sqlite3.connect(relay.ROOT / "runtime.sqlite3")) as activity:
            runtime.prepare(activity)
            with patch.object(relay, "notify"), patch.object(runtime, "response_guides", return_value=[]):
                verify(db, activity)
