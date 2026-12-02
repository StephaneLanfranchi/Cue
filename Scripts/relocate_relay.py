"""Move an offline Cue data set to an unused directory, preserving message and job IDs."""
import argparse
from contextlib import closing
import fcntl
import json
import os
from pathlib import Path
import sqlite3
import tempfile


ADDRESSES = {"claude-code": "claude", "codex-cli": "codex", "gemini-cli": "gemini", "cursor-agent": "cursor"}
STATE_FILES = ("models.json", "notifications.json", "notified-questions.json", "project-*.chat.json",
               "project-*.chat.waiting-*.json", "send-*.json")


def copy_database(source, target):
    with closing(sqlite3.connect(source.as_uri() + "?mode=ro", uri=True)) as reader:
        with closing(sqlite3.connect(target)) as writer:
            reader.backup(writer)


def validate(db):
    if db.execute("PRAGMA integrity_check").fetchall() != [("ok",)] or db.execute("PRAGMA foreign_key_check").fetchone():
        raise ValueError("SQLite integrity check failed.")


def relocate(source, target, project_move):
    if target.exists():
        raise FileExistsError(f"Destination already exists: {target}")
    if not (source / "mailbox.sqlite3").is_file():
        raise FileNotFoundError("Cue mailbox database not found.")
    target.parent.mkdir(parents=True, exist_ok=True)
    with (source / "app-session.lock").open("a") as lock, tempfile.TemporaryDirectory(dir=target.parent) as tmp:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        staged = Path(tmp) / "Relay"
        staged.mkdir(mode=0o700)
        copy_database(source / "mailbox.sqlite3", staged / "mailbox.sqlite3")
        with closing(sqlite3.connect(staged / "mailbox.sqlite3")) as db, db:
            aliases = {}
            for number, project, name, program in db.execute("SELECT id,project_id,name,program FROM agents").fetchall():
                address = "user" if program.endswith("-user") else ADDRESSES.get(program)
                if address:
                    aliases.setdefault(project, {})[name] = address
                    db.execute("UPDATE agents SET name=?,program=? WHERE id=?",
                               (address, "cue-user" if address == "user" else program, number))
            for number, project, raw in db.execute("SELECT id,project_id,recipients_json FROM messages").fetchall():
                recipients = json.loads(raw)
                names = aliases.get(project, {})
                for role in ("to", "cc", "bcc"):
                    if role in recipients:
                        recipients[role] = [names.get(name, name) for name in recipients[role]]
                db.execute("UPDATE messages SET recipients_json=? WHERE id=?", (json.dumps(recipients), number))
            # Keep administrative entries in the archive and out of conversation lists.
            db.execute("UPDATE messages SET topic='cue-system' WHERE thread_id IS NULL AND subject LIKE 'Contact approved:%'")
            if project_move:
                db.execute("UPDATE projects SET human_key=? WHERE human_key=?", (project_move[1], project_move[0]))
            validate(db)

        if (source / "runtime.sqlite3").is_file():
            copy_database(source / "runtime.sqlite3", staged / "runtime.sqlite3")
            with closing(sqlite3.connect(staged / "runtime.sqlite3")) as db, db:
                if project_move:
                    for table in ("turns", "cue_opinions", "cue_plan_updates", "parallel_steps"):
                        if db.execute("SELECT 1 FROM sqlite_master WHERE type='table' AND name=?", (table,)).fetchone():
                            db.execute(f"UPDATE {table} SET project=? WHERE project=?", (project_move[1], project_move[0]))
                validate(db)

        for pattern in STATE_FILES:
            for file in source.glob(pattern):
                document = json.loads(file.read_bytes())
                if isinstance(document, dict) and project_move and document.get("project") == project_move[0]:
                    document["project"] = project_move[1]
                if file.name.startswith("project-") and isinstance(document, dict):
                    project_id = int(file.name.split("-", 1)[1].split(".", 1)[0])
                    key = document.get("scoped_draft_for")
                    if isinstance(key, str) and ":" in key:
                        number, address = key.split(":", 1)
                        document["scoped_draft_for"] = number + ":" + aliases.get(project_id, {}).get(address, address)
                (staged / file.name).write_text(json.dumps(document, ensure_ascii=False))
        if target.exists():
            raise FileExistsError(target)
        staged.rename(target)


if __name__ == "__main__":
    os.umask(0o077)
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("source", type=Path)
    parser.add_argument("target", type=Path)
    parser.add_argument("--relocate-project", nargs=2, metavar=("OLD", "NEW"),
                        help="Update a project directory reference when its files have also been moved.")
    args = parser.parse_args()
    relocate(args.source.resolve(), args.target.resolve(), args.relocate_project)
