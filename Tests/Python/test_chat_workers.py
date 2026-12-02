import io
import json
from pathlib import Path
import sqlite3
import tempfile
import threading
import unittest
from unittest.mock import patch
from uuid import uuid4

import mailbox_relay as relay
import test_chat_audience


class ChatWorkerTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        self.file = self.root / "mail.sqlite"
        self.project = Path("/project")
        self.db = test_chat_audience.mailbox(self, self.file, self.project)
        self.lane = self.root / "project-1.chat.json"
        self.lane.write_text('{"cursor":0}')
        for field, value in (("ROOT", self.root), ("MAILBOX", self.file), ("notify", lambda db: None)):
            mock = patch.object(relay, field, value)
            mock.start()
            self.addCleanup(mock.stop)

    def request(self, agent, thread):
        topic = "mac-chat-address-" + ("claude" if agent == relay.CLAUDE else "codex")
        return relay.publish_mail(self.db, self.project, relay.USER, [agent], "Question",
                                  thread=thread, topic=topic, subject="Sujet")

    def test_overlap_order_and_delivery_once_after_restart(self):
        a = self.request(relay.CODEX, "A")
        b = self.request(relay.CLAUDE, "B")
        later = self.request(relay.CODEX, "A")
        both_started = threading.Barrier(3)
        release = threading.Event()
        calls = []

        def ask(agent, prompt, selected, request_id, **kwargs):
            calls.append(request_id)
            if request_id in (a, b):
                both_started.wait(timeout=5)
                self.assertTrue(release.wait(5))
            else:
                self.assertIn("réponse A", prompt)
            return "réponse A" if request_id == a else "OK"

        with patch.object(relay, "ask", ask):
            workers = relay.ChatWorkers()
            try:
                workers.schedule(self.db, self.lane, self.project, {})
                both_started.wait(timeout=5)
                workers.schedule(self.db, self.lane, self.project, {})
                self.assertCountEqual(calls, [a, b])
                self.assertEqual(json.loads(self.lane.read_text())["cursor"], later)
            finally:
                release.set()
                workers.close(interrupt=False)
            # Simulate a crash after the mail reply was committed and before its job was removed.
            job = self.lane.with_suffix(f".waiting-{a}.json")
            job.write_text(json.dumps({"cursor": a - 1, "target": a, "thread": "A"}))
            for _ in range(3):
                workers = relay.ChatWorkers()
                workers.schedule(self.db, self.lane, self.project, {})
                workers.close(interrupt=False)
        self.assertCountEqual(calls, [a, b, later])
        replies = self.db.execute("""SELECT json_extract(archive_metadata_json,'$.reply_to'),count(*) FROM messages
            WHERE json_extract(archive_metadata_json,'$.reply_to') IS NOT NULL GROUP BY 1 ORDER BY 1""").fetchall()
        self.assertEqual(replies, [(a, 1), (b, 1), (later, 1)])
        self.assertEqual(list(self.root.glob("*.waiting-*.json")), [])

    def test_shutdown_leaves_request_available_without_retry_delay(self):
        number = self.request(relay.CLAUDE, "A")
        started = threading.Event()
        def interrupted(*args, stop_event, **kw):
            started.set()
            self.assertTrue(stop_event.wait(5))
            raise RuntimeError("Interrompu")
        with patch.object(relay, "ask", interrupted):
            workers = relay.ChatWorkers()
            workers.schedule(self.db, self.lane, self.project, {})
            self.assertTrue(started.wait(5))
            workers.close()
        job = self.lane.with_suffix(f".waiting-{number}.json")
        self.assertNotIn("retry_after", json.loads(job.read_text()))
        with patch.object(relay, "ask", return_value="Repris") as resumed:
            workers = relay.ChatWorkers()
            workers.schedule(self.db, self.lane, self.project, {})
            workers.close(interrupt=False)
        resumed.assert_called_once()
        self.assertFalse(job.exists())

    def test_publication_retry_resumes_the_saved_draft_without_running_the_agent(self):
        number = self.request(relay.CODEX, "A")
        job = self.lane.with_suffix(f".waiting-{number}.json")
        job.write_text(json.dumps({"cursor": number - 1, "target": number, "thread": "A"}))
        draft = "--subject=privé\n- sujet = texte"
        with patch.object(relay, "ask", return_value=draft) as ask, \
             patch.object(relay.mail_store, "publish", side_effect=sqlite3.OperationalError(draft)), \
             patch.object(relay.sys, "stderr", new_callable=io.StringIO) as log:
            relay.process(self.db, job, {}, relay.handle_chat, self.project, {})
            retry = json.loads(job.read_text())
            self.assertEqual(retry["error_phase"], "publication")
            self.assertEqual(retry["error_operation"], "reply")
            self.assertEqual(retry["error_agent"], "Codex")
            self.assertEqual(retry["error_parent"], number)
            self.assertEqual(retry["retry_after"] - retry["error_at"], 60)
            self.assertEqual(retry["draft"], draft)
            self.assertNotIn("privé", retry["error"] + log.getvalue())
            relay.process(self.db, job, {}, relay.handle_chat, self.project, {})
            ask.assert_called_once()
        with patch.object(relay.time, "time", return_value=retry["retry_after"]), \
             patch.object(relay, "ask", side_effect=AssertionError("draft was regenerated")):
            relay.process(self.db, job, {}, relay.handle_chat, self.project, {})
        self.assertFalse(job.exists())
        self.assertEqual(self.db.execute("SELECT count(*) FROM messages WHERE body_md=?", (draft,)).fetchone()[0], 1)

    def test_suspended_request_allows_only_a_reference_dependency_to_pass(self):
        first = self.request(relay.CODEX, "A")
        later = self.request(relay.CLAUDE, "A")
        reference = self.request(relay.CODEX, "A")
        ticket = uuid4().hex
        self.db.execute("UPDATE messages SET topic=? WHERE id=?", ("mac-chat-address-codex--"+ticket+"--ref1", reference))
        (self.root / f"send-{ticket}.json").write_text(json.dumps({
            "project": str(self.project), "thread": "A", "models": {}, "extensions": {},
            "references": [{"title":"Source", "scope":"link", "text":"", "fromDiscussion":True}]}))
        self.lane.write_text(json.dumps({"cursor": first}))
        job = self.lane.with_suffix(f".waiting-{first}.json")
        # Older deferred files can lack the discussion key.
        job.write_text(json.dumps({"cursor": first - 1, "target": first, "waiting": "references"}))
        with patch.object(relay, "ask", return_value="OK") as provider:
            for _ in range(3):
                workers = relay.ChatWorkers()
                workers.schedule(self.db, self.lane, self.project, {})
                workers.close(interrupt=False)
        self.assertEqual([call.kwargs["request_id"] for call in provider.call_args_list], [reference, first, later])
