from concurrent.futures import ThreadPoolExecutor
from contextlib import closing
from pathlib import Path
import sqlite3
import tempfile
import threading
import time
import unittest

import mail_store


PARTICIPANTS = {"User": "local-user", "First": "first-cli", "Second": "second-cli"}


class MailStoreTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.directory = Path(temp.name)
        self.path = self.directory / "mail.sqlite3"
        mail_store.initialize(self.path)
        self.db = self.connect()
        self.addCleanup(self.db.close)
        self.project = Path("/project")
        self.project_id = mail_store.register(self.db, self.project, PARTICIPANTS)

    def connect(self):
        return sqlite3.connect(self.path, isolation_level=None)

    def send(self, *recipients, **kwargs):
        return mail_store.publish(self.db, self.project, "User", recipients, "Question", subject="Sujet", **kwargs)

    def test_delivery_receipts_and_reply_chain(self):
        before = time.time_ns() // 1000
        request = self.send("First", "First", "Second", topic="group")
        repeated = self.send("First", "Second", topic="group")
        self.assertGreater(repeated, request)
        self.assertEqual(self.db.execute("SELECT count(*) FROM message_recipients WHERE message_id=?",
                                         (request,)).fetchone()[0], 2)
        mail_store.mark_read(self.db, self.project, "First", request)
        receipt = self.db.execute("SELECT read_ts FROM message_recipients WHERE message_id=? ORDER BY agent_id",
                                  (request,)).fetchall()
        self.assertGreaterEqual(receipt[0][0], before)
        self.assertLessEqual(receipt[0][0], time.time_ns() // 1000)
        self.assertIsNone(receipt[1][0])
        mail_store.mark_read(self.db, self.project, "First", request)
        self.assertEqual(self.db.execute("SELECT max(read_ts) FROM message_recipients").fetchone()[0], receipt[0][0])
        reply = mail_store.publish(self.db, self.project, "First", ["User"], "Réponse", parent=request)
        child = mail_store.publish(self.db, self.project, "Second", ["User"], "Synthèse", parent=reply)
        for number, parent in ((reply, request), (child, reply)):
            self.assertEqual(self.db.execute("""SELECT thread_id,topic,subject,json_extract(archive_metadata_json,'$.reply_to')
                                             FROM messages WHERE id=?""", (number,)).fetchone(),
                             (str(request), "group", "Re: Sujet", parent))

    def test_atomic_registration_and_recipient_validation(self):
        self.db.execute("UPDATE agents SET retired_at=123 WHERE name='Second'")
        with self.assertRaises(ValueError):
            mail_store.register(self.db, self.project, {"New": "new-cli", "Second": "wrong-cli"})
        self.assertFalse(self.db.execute("SELECT 1 FROM agents WHERE name='New'").fetchone())
        with self.assertRaises(ValueError):
            self.send("First", "Second")
        self.assertFalse(self.db.execute("SELECT 1 FROM messages").fetchone())
        second_id = self.db.execute("SELECT id FROM agents WHERE name='Second'").fetchone()[0]
        self.assertEqual(mail_store.register(self.db, self.project, PARTICIPANTS), self.project_id)
        self.assertEqual(self.db.execute("SELECT id,retired_at FROM agents WHERE name='Second'").fetchone(),
                         (second_id, None))
        number = self.send("Second")
        mail_store.register(self.db, "/other", PARTICIPANTS)
        with self.assertRaises(ValueError):
            mail_store.publish(self.db, "/other", "Second", ["User"], "Cross-project", parent=number)
        with self.assertRaises(ValueError):
            mail_store.mark_read(self.db, "/other", "Second", number)
        with self.assertRaises(ValueError):
            mail_store.mark_read(self.db, self.project, "First", number)
        self.assertFalse(self.db.in_transaction)

    def test_concurrent_replies_and_peer_retries(self):
        request = self.send("First", thread="design", topic="chat")
        barrier = threading.Barrier(4)

        def reply(_):
            with closing(self.connect()) as db:
                barrier.wait(timeout=5)
                return mail_store.publish(db, self.project, "First", ["User"], "Done", parent=request)

        with ThreadPoolExecutor(max_workers=4) as pool:
            replies = set(pool.map(reply, range(4)))
        self.assertEqual(len(replies), 1)
        self.assertEqual(self.db.execute("SELECT thread_id FROM messages WHERE id=?", (replies.pop(),)).fetchone(),
                         ("design",))
        number = self.send("First", topic="cue-peer-ticket")
        self.assertEqual(self.send("First", topic="cue-peer-ticket"), number)
        with self.assertRaises(ValueError):
            self.send("Second", topic="cue-peer-ticket")

    def test_delivery_rolls_back_if_writing_a_later_recipient_fails(self):
        self.db.execute("""CREATE TEMP TRIGGER fail_second BEFORE INSERT ON message_recipients
                        WHEN NEW.agent_id=(SELECT id FROM agents WHERE name='Second')
                        BEGIN SELECT RAISE(ABORT,'interrupted'); END""")
        with self.assertRaises(sqlite3.IntegrityError):
            self.send("First", "Second")
        for table in ("messages", "message_recipients"):
            self.assertEqual(self.db.execute(f"SELECT count(*) FROM {table}").fetchone()[0], 0)
        self.assertFalse(self.db.in_transaction)

    def test_concurrent_initialization_preserves_every_committed_message_on_reopen(self):
        target = self.directory / "nouveau dossier" / "mail.sqlite3"
        barrier = threading.Barrier(4)

        def create_and_send(number):
            barrier.wait(timeout=5)
            mail_store.initialize(target)
            with closing(sqlite3.connect(target, isolation_level=None)) as db:
                mail_store.register(db, self.project, PARTICIPANTS)
                return mail_store.publish(db, self.project, "User", ["First"], str(number))

        with ThreadPoolExecutor(max_workers=4) as pool:
            message_ids = list(pool.map(create_and_send, range(4)))
        mail_store.initialize(target)
        with closing(sqlite3.connect(target)) as db:
            self.assertEqual(dict(db.execute("SELECT id,body_md FROM messages")),
                             {message_id: str(i) for i, message_id in enumerate(message_ids)})
            self.assertEqual(len(set(message_ids)), 4)
            self.assertEqual(db.execute("SELECT count(*) FROM message_recipients").fetchone()[0], 4)
            self.assertEqual(db.execute("PRAGMA journal_mode").fetchone()[0], "wal")
        self.assertEqual(list(target.parent.glob(".cue-mail-*")), [])
