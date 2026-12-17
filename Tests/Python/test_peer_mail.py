import io
import json
from contextlib import closing, redirect_stdout
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

import mail_store
import peer_mail as peer


def request(identifier, method, **params):
    return {"jsonrpc": "2.0", "id": identifier, "method": method, "params": params}


def wire(requests):
    return "".join(json.dumps(item) + "\n" for item in requests)


class ExternalPeerTests(unittest.TestCase):
    def setUp(self):
        temp = self.enterContext(tempfile.TemporaryDirectory())
        self.project = Path(temp).resolve()
        relay = peer.relay
        self.enterContext(patch.object(relay, "ROOT", self.project / "store"))
        self.enterContext(patch.object(relay, "MAILBOX", relay.ROOT / "mailbox.sqlite3"))
        self.wake = self.enterContext(patch.object(relay, "wake_external_relay"))

    def session(self, sender, *calls):
        requests = [request(0, "initialize", protocolVersion="2025-11-25"), *calls]
        stdin = io.TextIOWrapper(io.BytesIO(wire(requests).encode()))
        with stdin, patch.object(sys, "stdin", stdin), redirect_stdout(io.StringIO()) as output:
            peer.serve(sender, self.project)
        return [json.loads(line)["result"] for line in output.getvalue().splitlines()[1:]]

    def tool(self, sender, name, **arguments):
        result, = self.session(sender, request(1, "tools/call", name=name, arguments=arguments))
        self.assertNotIn("isError", result)
        return json.loads(result["content"][0]["text"])

    def test_stdio_handshake_discovery_and_invalid_calls(self):
        calls = [request(0, "tools/list"), request(1, "initialize", protocolVersion="future"),
                 {"jsonrpc": "2.0", "method": "notifications/initialized"}, request(2, "tools/list"),
                 request(3, "tools/call", name="bogus"), request(4, "ping"),
                 request(5, "tools/call", name=peer.SEND, arguments={"body": "Hello"})]
        run = subprocess.run([sys.executable, "-IB", peer.__file__, "--agent", "claude"],
                             input="bad json\n" + wire(calls), text=True, capture_output=True, timeout=5)
        self.assertEqual((run.returncode, run.stderr), (0, ""))
        rows = [json.loads(line) for line in run.stdout.splitlines()]
        self.assertEqual([row["id"] for row in rows], [None, 0, 1, 2, 3, 4, 5])
        self.assertEqual(rows[0]["error"]["code"], -32700)
        self.assertIn("error", rows[1])
        self.assertEqual(rows[2]["result"]["protocolVersion"], peer.PROTOCOLS[0])
        tools = rows[3]["result"]["tools"]
        self.assertEqual([tool["name"] for tool in tools], [peer.SEND, peer.AWAIT])
        self.assertTrue(all("project" in tool["inputSchema"]["required"] for tool in tools))
        self.assertEqual(rows[4]["error"]["code"], -32602)
        self.assertEqual(rows[5]["result"], {})
        self.assertTrue(rows[6]["result"]["isError"])

    def test_each_session_gets_only_its_answer_even_after_reconnect(self):
        for sender, recipient in ((peer.relay.CLAUDE, peer.relay.CODEX), (peer.relay.CODEX, peer.relay.CLAUDE)):
            call = request(1, "tools/call", name=peer.SEND, arguments={"body": "Question"})
            first, retry = self.session(sender, call, call)
            self.assertEqual(first, retry)
            first_ticket = json.loads(first["content"][0]["text"])["ticket"]
            second = self.tool(sender, peer.SEND, body="Question")
            self.assertNotEqual(first_ticket, second["ticket"])
            first_id, retry_id, second_id = (args.args[0] for args in self.wake.call_args_list[-3:])
            self.assertEqual(first_id, retry_id)
            self.assertNotEqual(first_id, second_id)
            pending = self.tool(sender, peer.AWAIT, ticket=first_ticket, timeout_seconds=0)
            self.assertEqual(pending["status"], "pending")
            with closing(peer.relay.open_mailbox()) as db:
                # The second session's answer can arrive before the first session's.
                mail_store.publish(db, self.project, recipient, [sender], "Seconde", parent=second_id)
                reply_id = mail_store.publish(db, self.project, recipient, [sender], "Première", parent=first_id)
                self.wake.reset_mock()
                for _ in range(2):
                    self.assertEqual(self.tool(sender, peer.AWAIT, ticket=first_ticket)["reply"], "Première")
                self.assertEqual(self.tool(sender, peer.AWAIT, ticket=second["ticket"])["reply"], "Seconde")
                stamp, = db.execute("SELECT read_ts FROM message_recipients WHERE message_id=?", (reply_id,)).fetchone()
                self.assertIsNotNone(stamp)
                self.wake.assert_not_called()
                with self.assertRaisesRegex(ValueError, "Unknown request"):
                    peer.await_reply(db, self.project, recipient, sender, first_ticket, 0)
                with self.assertRaisesRegex(ValueError, "Unknown request"):
                    peer.await_reply(db, self.project.parent, sender, recipient, first_ticket, 0)

    def test_wake_failure_returns_ticket_and_recorded_provider_error_is_terminal(self):
        self.wake.side_effect = OSError("worker unavailable")
        sender = peer.relay.CLAUDE
        saved = self.tool(sender, peer.SEND, body="Bonjour")
        self.assertEqual(saved["status"], "pending")
        self.assertIn("detail", saved)
        number, = self.wake.call_args.args
        self.assertEqual(self.tool(sender, peer.AWAIT, ticket=saved["ticket"]), saved)
        with closing(peer.relay.open_mailbox()) as db:
            db.execute("INSERT INTO peer_failures VALUES(?,?)", (number, "Compte indisponible"))
        self.wake.reset_mock()
        failed = self.tool(sender, peer.AWAIT, ticket=saved["ticket"])
        self.assertEqual(failed, dict(ticket=saved["ticket"], status="failed", detail="Compte indisponible"))
        self.wake.assert_not_called()

    def test_await_observes_committed_reply_from_worker(self):
        saved = self.tool(peer.relay.CODEX, peer.SEND, body="Bonjour")
        def finish(number):
            with closing(peer.relay.open_mailbox()) as db:
                mail_store.publish(db, self.project, peer.relay.CLAUDE, [peer.relay.CODEX], "Reçu", parent=number)
        self.wake.side_effect = finish
        result = self.tool(peer.relay.CODEX, peer.AWAIT, ticket=saved["ticket"], timeout_seconds=1)
        self.assertEqual(result["reply"], "Reçu")

    def test_in_app_delegation_is_linked_to_the_originating_discussion(self):
        relay = peer.relay
        with closing(relay.open_mailbox()) as db:
            relay.prepare_project(db, self.project, [relay.CODEX, relay.CLAUDE])
            origin = mail_store.publish(db, self.project, relay.USER, [relay.CODEX], "Confie la lecture à Claude.",
                                        thread="discussion", topic="mac-chat-address-codex", intent="task")
        args = {"body": "Vérifie le lot B."}
        saved = peer.call(peer.SEND, args, self.project, relay.CODEX, "a" * 32, origin)
        self.assertEqual(saved, peer.call(peer.SEND, args, self.project, relay.CODEX, "b" * 32, origin))
        with closing(relay.open_mailbox()) as db:
            number, thread = db.execute("SELECT id,thread_id FROM messages WHERE topic=?", (peer.TOPIC + saved["ticket"],)).fetchone()
            self.assertEqual(thread, "discussion")
            mail_store.publish(db, self.project, relay.CLAUDE, [relay.CODEX], "Iris-42", parent=number)
            shared = relay.shared_messages(db, self.project, "discussion", 0)
            self.assertEqual([row["text"] for row in shared[1:]], ["Vérifie le lot B.", "Iris-42"])
            self.assertEqual(shared[1]["assigned_to"], ["Claude Code"])
            self.assertEqual(shared[2]["reply_to"], number)
            self.assertEqual([row["text"] for row in relay.shared_messages(db, self.project, "discussion", origin)],
                             ["Iris-42"])
            self.assertEqual(peer.await_reply(db, self.project, relay.CODEX, relay.CLAUDE, saved["ticket"], 0, origin)["reply"], "Iris-42")
            with self.assertRaises(ValueError):
                peer.await_reply(db, self.project, relay.CODEX, relay.CLAUDE, saved["ticket"], 0, origin + 1)
        with self.assertRaises(ValueError):
            peer.call(peer.SEND, args, self.project, relay.CLAUDE, "c" * 32, origin)

    def test_fixed_project_cannot_be_overridden(self):
        denied, = self.session(peer.relay.CODEX, request(1, "tools/call", name=peer.SEND,
                               arguments={"project": str(self.project.parent), "body": "Bonjour"}))
        self.assertTrue(denied["isError"])
        self.assertFalse(peer.relay.MAILBOX.exists())
        self.wake.assert_not_called()

    def test_live_context_is_limited_to_public_messages_in_the_same_thread(self):
        relay = peer.relay
        with closing(relay.open_mailbox()) as db:
            relay.prepare_project(db, self.project, list(relay.NAMES))
            def send(body, owner=relay.CODEX, thread="A", intent="reply"):
                return mail_store.publish(db, self.project, relay.USER, [owner], body,
                                          thread=thread, topic="mac-chat-address-" + owner, intent=intent)
            private = send("Private", intent=None)
            origin = send("Task", intent="task")
            send("Other thread", thread="B")
            self.assertEqual(peer.call(peer.READ, {}, self.project, relay.CODEX, "", origin)["messages"], [])
            later = send("Question", relay.CLAUDE)
            mail_store.publish(db, self.project, relay.CLAUDE, [relay.USER], "Answer", parent=later)
            history = peer.call(peer.READ, {}, self.project, relay.CODEX, "", origin)["messages"]
            self.assertEqual([entry["text"] for entry in history], ["Question", "Answer"])
            self.assertEqual(history[1]["reply_to"], later)
            self.assertEqual(history[0]["assigned_to"], ["Claude Code"])
            with self.assertRaises(ValueError):
                peer.call(peer.READ, {}, self.project, relay.CLAUDE, "", origin)
            with self.assertRaises(ValueError):
                peer.call(peer.READ, {}, self.project, relay.CODEX, "", private)
