from contextlib import closing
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
import runtime_events as runtime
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

    def run_pass(self, project):
        workers = relay.ChatWorkers()
        try:
            workers.schedule(self.db, self.lane, project, {})
        finally:
            workers.close(interrupt=False)

    def test_completed_edit_survives_crash_before_draft_and_changed_history(self):
        project = self.root.resolve()
        relay.prepare_project(self.db, project, [relay.CLAUDE, relay.CODEX])
        request = relay.publish_mail(self.db, project, relay.USER, [relay.CODEX], "Append one line",
                                     thread="A", topic="mac-chat-address-codex", intent="reply")
        note = project / "note.txt"
        save = relay.save

        def interrupt(state, path):
            if state.get("draft"):
                raise SystemExit
            save(state, path)

        def invoke(root, turn, *args, **kwargs):
            if kwargs["project_edits"] and turn.request_id == request:
                with note.open("a") as out:
                    out.write("added\n")
            return "Complete"

        with patch.object(runtime, "invoke", invoke):
            with patch.object(relay, "save", interrupt):
                self.run_pass(project)
            self.assertEqual(note.read_text(), "added\n")
            self.assertFalse(relay.message(self.db, relay.CODEX, relay.USER, "1", (), project))
            relay.publish_mail(self.db, project, relay.USER, [relay.CLAUDE], "Status?",
                               thread="A", topic="mac-chat-address-claude", intent="reply")
            self.run_pass(project)
        self.assertEqual(note.read_text(), "added\n")
        replies = self.db.execute("""SELECT body_md FROM messages
            WHERE json_extract(archive_metadata_json,'$.reply_to')=?""", (request,)).fetchall()
        self.assertEqual(replies, [("Complete",)])

    def test_handoff_releases_writer_until_approval_and_reacquires_before_resume(self):
        project = self.root.resolve()
        payload = dict(project=str(project), thread="A", mode="group-claude+codex",
                       body="@Codex Draft the release, then once approved @Claude implement it")
        with patch.object(relay.sys, "stdin", io.StringIO(json.dumps(payload))), patch.object(relay, "models", dict):
            relay.app_command(self.db, "--send-chat")
        request = self.db.execute("SELECT max(id) FROM messages").fetchone()[0]
        with patch.object(relay, "ask", return_value="OK") as ask:
            self.run_pass(project)
            job = self.lane.with_suffix(f".waiting-{request}.json")
            self.assertEqual(json.loads(job.read_text())["waiting"], "question")
            other = relay.publish_mail(self.db, project, relay.USER, [relay.CODEX], "Edit note.txt",
                                       thread="B", topic="mac-chat-address-codex", intent="reply")
            self.run_pass(project)
            self.assertEqual([call.kwargs["request_id"] for call in ask.call_args_list], [request, other])
            self.assertTrue(ask.call_args.kwargs["project_edits"])
            with closing(sqlite3.connect(self.root / "runtime.sqlite3")) as activity, activity:
                turn = activity.execute("SELECT turn_id FROM chat_questions").fetchone()[0]
                relay.inline_questions.respond(activity, project, request, turn, "0", "")
            with relay.parallel_steps.try_writer(self.root, project):
                self.run_pass(project)
                self.assertEqual(ask.call_count, 2)
            self.run_pass(project)
            self.assertEqual(ask.call_count, 3)
            self.assertEqual(ask.call_args.args[0], relay.CLAUDE)
            self.assertTrue(ask.call_args.kwargs["project_edits"])
            self.assertFalse(job.exists())

    def test_project_writes_wait_across_threads_and_scheduler_passes(self):
        started, release = threading.Event(), threading.Event()
        calls = []
        def ask(agent, prompt, selected, request_id, **kwargs):
            calls.append((request_id, kwargs["project_edits"]))
            started.set()
            release.wait(5)
            return "OK"

        requests = [relay.publish_mail(self.db, self.project, relay.USER, [agent], "Edit",
                    thread=thread, topic="mac-chat-address-" + agent, intent=intent)
                    for agent, thread, intent in (("codex", "A", "task"), ("claude", "B", "reply"),
                                                  ("codex", "C", "task"))]
        with patch.object(relay, "ask", ask):
            workers = relay.ChatWorkers()
            try:
                for _ in range(2):
                    workers.schedule(self.db, self.lane, self.project, {})
                    self.assertTrue(started.wait(3))
                    for number in requests[1:]:
                        job = self.lane.with_suffix(f".waiting-{number}.json")
                        state = json.loads(job.read_text())
                        self.assertTrue(state.get("queued") and state.get("waiting_for_project"))
                self.assertEqual(calls, [(requests[0], True)])
            finally:
                release.set()
                workers.close(interrupt=False)
            for _ in range(2):
                workers = relay.ChatWorkers()
                workers.schedule(self.db, self.lane, self.project, {})
                workers.close(interrupt=False)
        self.assertEqual(calls, [(number, True) for number in requests])

    def test_chat_bypasses_another_agents_task_but_not_its_own(self):
        task = relay.publish_mail(self.db, self.project, relay.USER, [relay.CODEX], "Implement X",
                                  thread="A", topic="mac-chat-address-codex", intent="task")
        started, release, answered = threading.Event(), threading.Event(), threading.Event()
        calls = []

        def ask(agent, prompt, selected, request_id, **kwargs):
            calls.append((request_id, prompt, kwargs["project_edits"]))
            if request_id == task:
                started.set()
                release.wait(5)
            else:
                answered.set()
            return "OK"

        with patch.object(relay, "ask", ask):
            workers = relay.ChatWorkers()
            try:
                workers.schedule(self.db, self.lane, self.project, {})
                self.assertTrue(started.wait(3))
                queued = relay.publish_mail(self.db, self.project, relay.USER, [relay.CODEX], "Status?",
                                            thread="A", topic="mac-chat-address-codex", intent="reply")
                chat = relay.publish_mail(self.db, self.project, relay.USER, [relay.CLAUDE], "Discuss Y",
                                          thread="A", topic="mac-chat-address-claude", intent="reply")
                workers.schedule(self.db, self.lane, self.project, {})
                self.assertTrue(answered.wait(3))
                waiting = self.lane.with_suffix(f".waiting-{queued}.json")
                self.assertTrue(json.loads(waiting.read_text())["queued"])
                self.assertEqual([c[0] for c in calls], [task, chat])
                self.assertEqual([c[2] for c in calls], [True, False])
                self.assertIn("Implement X", calls[1][1])
                self.assertIn('"assigned_to": ["Codex"]', calls[1][1])
            finally:
                release.set()
                workers.close(interrupt=False)
            workers = relay.ChatWorkers()
            workers.schedule(self.db, self.lane, self.project, {})
            workers.close(interrupt=False)
            self.assertEqual([c[0] for c in calls], [task, chat, queued])

    def test_a_question_does_not_suspend_another_agent_in_the_same_thread(self):
        first = self.request(relay.CODEX, "A")
        later = self.request(relay.CODEX, "A")
        other = self.request(relay.CLAUDE, "A")
        def ask(*args, request_id, **kw):
            if request_id == first:
                raise relay.inline_questions.AwaitingAnswer()
            return "OK"
        with patch.object(relay, "ask", side_effect=ask) as provider:
            for _ in range(2):
                workers = relay.ChatWorkers()
                workers.schedule(self.db, self.lane, self.project, {})
                workers.close(interrupt=False)
            calls = [call.kwargs["request_id"] for call in provider.call_args_list]
            self.assertIn(other, calls)
            self.assertNotIn(later, calls)
            self.assertEqual(calls.count(other), 1)

    def test_premature_draft_waits_for_every_peer_and_resumes_read_only(self):
        number = self.request(relay.CODEX, "A")
        job = self.lane.with_suffix(f".waiting-{number}.json")
        job.write_text(json.dumps({"cursor": number - 1, "target": number, "thread": "A"}))
        def delegate(*args, **kwargs):
            for name in ("X", "Y"):
                relay.mail_store.publish(self.db, self.project, relay.CODEX, [relay.CLAUDE], name,
                                         topic="cue-peer-" + name, thread="A", origin_request=number)
            return "Draft before verification"

        def run():
            relay.process(self.db, job, {}, relay.handle_chat, self.project, {})

        with patch.object(relay, "ask", side_effect=delegate), patch.object(relay, "deliver_external"):
            run()
            self.assertEqual(json.loads(job.read_text())["waiting"], "peer")
            first, second = [row[0] for row in self.db.execute("SELECT id FROM messages WHERE id>? ORDER BY id", (number,))]
            relay.publish_mail(self.db, self.project, relay.CLAUDE, [relay.CODEX], "Answer Y", parent=second)
            run()
            self.assertIsNone(relay.message(self.db, relay.CODEX, relay.USER, "1", (), self.project))
        relay.publish_mail(self.db, self.project, relay.CLAUDE, [relay.CODEX], "Answer X", parent=first)
        with patch.object(relay, "ask", return_value="Final") as summary:
            run()
            summary.assert_called_once()
            for part in ("Answer X", "Answer Y", "Draft before verification"):
                self.assertIn(part, summary.call_args.args[1])
            self.assertFalse(summary.call_args.kwargs.get("project_edits"))
            self.assertFalse(summary.call_args.kwargs.get("peer_messages"))
        self.assertEqual(relay.message(self.db, relay.CODEX, relay.USER, "1", (), self.project)[2], "Final")
        self.assertFalse(job.exists())

    def test_consultation_retries_failed_verification_before_synthesis(self):
        number = relay.publish_mail(self.db, self.project, relay.USER, [relay.GEMINI], "Check",
                                    thread="A", topic="mac-chat-consult-34")
        job = self.lane.with_suffix(f".waiting-{number}.json")
        job.write_text(json.dumps({"cursor": number - 1, "target": number, "thread": "A"}))
        with patch.object(relay, "ask", side_effect=["Question", RuntimeError("Unavailable"), "Evidence", "Final"]) as ask:
            relay.process(self.db, job, {}, relay.handle_chat, self.project, {})
            retry = json.loads(job.read_text())
            self.assertEqual(retry["error_agent"], "Cursor Agent")
            self.assertEqual(retry["error_phase"], "generation")
            self.assertEqual(ask.call_count, 2)
            with patch.object(relay.time, "time", return_value=retry["retry_after"]):
                relay.process(self.db, job, {}, relay.handle_chat, self.project, {})
            self.assertEqual([call.args[0] for call in ask.call_args_list], ["gemini", "cursor", "cursor", "gemini"])
            self.assertIn("Question", ask.call_args.args[1])
            self.assertIn("Evidence", ask.call_args.args[1])
            self.assertFalse(job.exists())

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
