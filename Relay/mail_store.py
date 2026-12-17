"""Cue's local mailbox. Connections used for writes run in SQLite autocommit mode."""

from contextlib import closing, contextmanager
import json
import os
from pathlib import Path
import sqlite3
import tempfile
import time
from localization import tr


_SCHEMA = """
CREATE TABLE projects (
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    human_key TEXT NOT NULL
);
CREATE INDEX project_directory ON projects(human_key);
CREATE TABLE agents (
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    project_id INTEGER NOT NULL REFERENCES projects(id),
    name TEXT NOT NULL COLLATE NOCASE,
    program TEXT NOT NULL,
    retired_at INTEGER,
    UNIQUE(project_id, name)
);
CREATE TABLE messages (
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    project_id INTEGER NOT NULL REFERENCES projects(id),
    sender_id INTEGER NOT NULL REFERENCES agents(id),
    thread_id TEXT,
    topic TEXT COLLATE NOCASE,
    subject TEXT NOT NULL,
    body_md TEXT NOT NULL,
    created_ts INTEGER NOT NULL,
    archive_metadata_json TEXT,
    attachments TEXT NOT NULL DEFAULT '[]',
    importance TEXT NOT NULL DEFAULT 'normal',
    ack_required INTEGER NOT NULL DEFAULT 0,
    recipients_json TEXT NOT NULL DEFAULT '{}'
);
CREATE INDEX message_thread ON messages(project_id, thread_id, id);
CREATE INDEX message_sender ON messages(project_id, sender_id, id);
CREATE TABLE message_recipients (
    message_id INTEGER NOT NULL REFERENCES messages(id),
    agent_id INTEGER NOT NULL REFERENCES agents(id),
    kind TEXT NOT NULL DEFAULT 'to',
    read_ts INTEGER,
    ack_ts INTEGER,
    PRIMARY KEY(message_id, agent_id)
);
CREATE INDEX recipient_inbox ON message_recipients(agent_id, message_id);
CREATE TABLE peer_failures (
    request_id INTEGER PRIMARY KEY REFERENCES messages(id),
    detail TEXT NOT NULL
);
"""


@contextmanager
def _write(db):
    db.execute("BEGIN IMMEDIATE")
    with db:
        yield


def initialize(path):
    """Publish a complete mailbox once, even when multiple Cue processes start together."""
    path = Path(path).absolute()
    if path.exists():
        return
    path.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.NamedTemporaryFile(dir=path.parent, prefix=".cue-mail-", delete=False) as file:
        staging = Path(file.name)
    try:
        with closing(sqlite3.connect(staging)) as db:
            db.executescript(_SCHEMA)
            db.execute("PRAGMA journal_mode=WAL")
        # The temporary file is on the same volume. A concurrent initializer can win
        # this link, but can never replace a mailbox that has already accepted writes.
        try:
            os.link(staging, path)
        except FileExistsError:
            pass
    finally:
        staging.unlink(missing_ok=True)


def _project_id(db, project):
    row = db.execute("SELECT id FROM projects WHERE human_key=? ORDER BY id LIMIT 1", (str(project),)).fetchone()
    return row[0] if row else None


def register(db, project, required):
    with _write(db):
        project_id = _project_id(db, project)
        if project_id is None:
            project_id = db.execute("INSERT INTO projects(human_key) VALUES(?)", (str(project),)).lastrowid
        for name, program in required.items():
            row = db.execute("SELECT id,program,retired_at FROM agents WHERE project_id=? AND name=?",
                             (project_id, name)).fetchone()
            if row is None:
                db.execute("INSERT INTO agents(project_id,name,program) VALUES(?,?,?)", (project_id, name, program))
            elif row[1] != program:
                raise ValueError(tr("The address {0} is already in use by another participant.").format(name))
            elif row[2] is not None:
                db.execute("UPDATE agents SET retired_at=NULL WHERE id=?", (row[0],))
        return project_id


def submitted_message(db, project, sender, thread, submission):
    row = db.execute("""SELECT m.id FROM messages m JOIN agents a ON a.id=m.sender_id
                        WHERE m.project_id=? AND m.thread_id=? AND a.name=?
                        AND json_extract(m.archive_metadata_json,'$.cue_submission')=? LIMIT 1""",
                     (_project_id(db, project), thread, sender, submission)).fetchone()
    return row[0] if row else None


def publish(db, project, sender, recipients, body, *, subject=None, parent=None, thread=None, topic=None,
            origin_request=None, intent=None, submission=None):
    if not recipients or isinstance(recipients, str):
        raise ValueError(tr("Choose at least one recipient."))
    with _write(db):
        addresses = list(dict.fromkeys(recipients))
        project_id = _project_id(db, project)
        agents = dict(db.execute("SELECT name,id FROM agents WHERE project_id=? AND retired_at IS NULL",
                                 (project_id,)))
        for name in (sender, *addresses):
            if name not in agents:
                raise ValueError(tr("The address {0} is unavailable in this project.").format(name))
        sender_id = agents[sender]
        metadata = {"cue_request": origin_request} if origin_request is not None else {}
        if submission is not None:
            # Check under the same write lock as insertion. Identical texts can be intentional.
            previous = submitted_message(db, project, sender, thread, submission)
            if previous is not None:
                return previous
            metadata["cue_submission"] = submission
        if parent is not None:
            original = db.execute("""SELECT subject,thread_id,topic,json_extract(archive_metadata_json,'$.cue_intent')
                                  FROM messages WHERE project_id=? AND id=?""",
                                  (project_id, parent)).fetchone()
            if original is None:
                raise ValueError(tr("The message to reply to is unavailable in this project."))
            existing = db.execute("""SELECT id FROM messages WHERE project_id=? AND sender_id=?
                                  AND json_extract(archive_metadata_json,'$.reply_to')=? ORDER BY id LIMIT 1""",
                                  (project_id, sender_id, parent)).fetchone()
            if existing:
                return existing[0]
            parent_subject, parent_thread, topic, intent = original
            thread = parent_thread or str(parent)
            if subject is None:
                subject = parent_subject if parent_subject.lower().startswith("re:") else f"Re: {parent_subject}"
            metadata["reply_to"] = parent
        elif topic and topic.startswith("cue-peer-") and len(topic) > len("cue-peer-"):
            existing = db.execute("""SELECT id,subject,body_md FROM messages WHERE project_id=? AND sender_id=?
                                  AND topic=? AND json_extract(archive_metadata_json,'$.reply_to') IS NULL
                                  ORDER BY id LIMIT 1""", (project_id, sender_id, topic)).fetchone()
            if existing:
                destinations = {row[0] for row in db.execute("""SELECT agent_id FROM message_recipients
                                                            WHERE message_id=? AND kind='to'""", (existing[0],))}
                if existing[1:] != (subject or "", body) or destinations != {agents[name] for name in addresses}:
                    raise ValueError(tr("This identifier already belongs to another request."))
                return existing[0]
        if intent:
            metadata["cue_intent"] = intent
        message_id = db.execute("""INSERT INTO messages(project_id,sender_id,thread_id,topic,subject,body_md,
                                created_ts,archive_metadata_json,recipients_json) VALUES(?,?,?,?,?,?,?,?,?)""",
                                (project_id, sender_id, thread, topic, subject or "", body, time.time_ns() // 1000,
                                 json.dumps(metadata), json.dumps({"to": addresses}))).lastrowid
        db.executemany("INSERT INTO message_recipients(message_id,agent_id) VALUES(?,?)",
                       ((message_id, agents[name]) for name in addresses))
        return message_id


def mark_read(db, project, agent, message_id):
    with _write(db):
        updated = db.execute("""UPDATE message_recipients SET read_ts=coalesce(read_ts,?)
                             WHERE message_id=? AND agent_id IN (
                                 SELECT a.id FROM agents a JOIN projects p ON p.id=a.project_id
                                 JOIN messages m ON m.project_id=p.id WHERE p.human_key=? AND a.name=? AND m.id=?)""",
                             (time.time_ns() // 1000, message_id, str(project), agent, message_id))
        if not updated.rowcount:
            raise ValueError(tr("This recipient did not receive this message in this project."))
