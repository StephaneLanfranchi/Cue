"""End-to-end mailbox delivery with real relay processes and local provider doubles."""
from concurrent.futures import ThreadPoolExecutor
from contextlib import closing
import json
from pathlib import Path
import sqlite3
import subprocess
import sys
import tempfile
import time
import unittest

import mailbox_relay as relay
import peer_mail
from test_peer_mail import request, wire


PROVIDER = '''
import json
from pathlib import Path
import sys
import time

provider = Path(sys.argv[0]).name
server = "app-server" in sys.argv
def emit(**event):
    print(json.dumps(event), flush=True)

if server:
    for line in sys.stdin:
        msg = json.loads(line)
        if msg["method"] == "initialized":
            continue
        if msg["method"] == "turn/start":
            prompt = msg["params"]["input"][0]["text"]
            emit(id=msg["id"], result={"turn":{"id":"active"}})
            break
        emit(id=msg["id"], result={"config":{}, "thread":{"id":"thread"}})
elif "--input-format" in sys.argv:
    prompt = json.loads(sys.stdin.readline())["message"]["content"]
else:
    prompt = sys.stdin.read()
marker, = [value for value in ("FROM_CLAUDE", "FROM_CODEX", "FROM_APP") if value in prompt]
project = Path.cwd()
with (project / (provider + ".calls")).open("a") as calls:
    calls.write(marker + "\\n")
if provider == "claude" and "CHECK_CONTEXT" in prompt:
    assert "LONG_TASK" in prompt and '"assigned_to": ["Codex"]' in prompt
    assert "Edit" not in sys.argv[sys.argv.index("--tools") + 1]
if server and "LONG_TASK" in prompt:
    for line in sys.stdin:
        msg = json.loads(line)
        assert msg["method"] == "turn/steer"
        assert msg["params"]["expectedTurnId"] == "active"
        emit(id=msg["id"], result={"turnId":"active"})
        if "claude answered FROM_APP" in msg["params"]["input"][0]["text"]:
            break
    else:
        sys.exit("Did not receive Claude's reply")
elif marker != "FROM_APP":
    for _ in range(300):
        if (project / "release").exists():
            break
        time.sleep(0.05)
    else:
        sys.exit("Timed out waiting for the two MCP clients to disconnect")

answer = provider + " answered " + marker
if server:
    text = json.dumps({"message":answer,"cue_question":None})
    emit(method="item/completed", params={"threadId":"thread","turnId":"active","item":{"type":"agentMessage","text":text}})
    emit(method="turn/completed", params={"threadId":"thread","turn":{"id":"active","status":"completed"}})
elif provider == "codex":
    if "--output-schema" in sys.argv:
        answer = json.dumps({"message": answer, "cue_question": None})
    Path(sys.argv[sys.argv.index("-o") + 1]).write_text(answer)
    print(json.dumps({"type": "turn.completed"}))
else:
    result = {"type": "result", "subtype": "success", "result": answer}
    if "--json-schema" in sys.argv:
        result["structured_output"] = {"message": answer, "cue_question": None}
    print(json.dumps(result))
'''


class MailDeliveryTests(unittest.TestCase):
    def setUp(self):
        self.home = Path(self.enterContext(tempfile.TemporaryDirectory())).resolve() / "Maison de Cécile #1"
        self.home.mkdir()
        self.project = self.home / "Project with spaces"
        self.project.mkdir()
        bin_dir = self.home / "bin"
        bin_dir.mkdir()
        for name in ("claude", "codex"):
            stub = bin_dir / name
            stub.write_text(f"#!{sys.executable}\n" + PROVIDER)
            stub.chmod(0o700)
        self.environment = {"HOME": str(self.home), "PATH": str(bin_dir), "TMPDIR": str(self.home)}
        self.file = self.home / "Library/Application Support/Cue/Relay/mailbox.sqlite3"

    def cli(self, args, stdin):
        run = subprocess.run([sys.executable, "-IB", *args], input=stdin, env=self.environment,
                             cwd=self.project, capture_output=True, text=True, timeout=20)
        self.assertEqual(run.returncode, 0, run.stderr)
        return run.stdout

    def tool(self, agent, name, **arguments):
        requests = [request(0, "initialize", protocolVersion=peer_mail.PROTOCOLS[0]),
                    request(1, "tools/call", name=name, arguments=arguments)]
        output = self.cli([peer_mail.__file__, "--agent", agent, "--project", str(self.project)], wire(requests))
        handshake, result = [json.loads(line)["result"] for line in output.splitlines()]
        self.assertEqual(handshake["protocolVersion"], peer_mail.PROTOCOLS[0])
        self.assertFalse(result.get("isError"), result)
        return json.loads(result["content"][0]["text"])

    def wait_for(self, condition, message):
        deadline = time.monotonic() + 10
        while not condition():
            if time.monotonic() >= deadline:
                self.fail(message)
            time.sleep(0.05)

    def deliveries(self):
        with closing(sqlite3.connect(self.file.as_uri() + "?mode=ro", uri=True)) as db:
            return db.execute("""SELECT s.name, a.name, m.body_md, r.read_ts IS NOT NULL
                FROM messages m JOIN agents s ON s.id=m.sender_id
                JOIN message_recipients r ON r.message_id=m.id
                JOIN agents a ON a.id=r.agent_id ORDER BY m.id""").fetchall()

    def test_external_sessions_disconnect_and_receive_their_own_peer_reply(self):
        agents = ("claude", "codex")
        markers = ("FROM_CLAUDE", "FROM_CODEX")
        with ThreadPoolExecutor(max_workers=2) as pool:
            sends = [pool.submit(self.tool, agent, peer_mail.SEND, body=marker)
                     for agent, marker in zip(agents, markers)]
            try:
                pending = [send.result() for send in sends]
                self.assertEqual([item["status"] for item in pending], ["pending", "pending"])
                tickets = [item["ticket"] for item in pending]
                self.assertNotEqual(*tickets)
                self.wait_for(lambda: all((self.project / (name + ".calls")).exists() for name in agents),
                              "Both detached workers should invoke their providers after MCP disconnection")
                checks = [pool.submit(self.tool, agent, peer_mail.AWAIT, ticket=ticket, timeout_seconds=0)
                          for agent, ticket in zip(agents, tickets)]
                self.assertEqual([check.result() for check in checks], pending)
            finally:
                (self.project / "release").touch()
            waits = [pool.submit(self.tool, agent, peer_mail.AWAIT, ticket=ticket, timeout_seconds=10)
                     for agent, ticket in zip(agents, tickets)]
            answers = [wait.result() for wait in waits]
        for answer, ticket, peer, marker in zip(answers, tickets, reversed(agents), markers):
            self.assertEqual(answer, {"status": "answered", "ticket": ticket, "reply": peer + " answered " + marker})
            self.assertEqual((self.project / (peer + ".calls")).read_text().splitlines(), [marker])
        self.assertCountEqual(self.deliveries(), [
            (relay.CLAUDE, relay.CODEX, "FROM_CLAUDE", True),
            (relay.CODEX, relay.CLAUDE, "FROM_CODEX", True),
            (relay.CODEX, relay.CLAUDE, "codex answered FROM_CLAUDE", True),
            (relay.CLAUDE, relay.CODEX, "claude answered FROM_CODEX", True),
        ])

    def test_new_app_session_delivers_a_direct_chat(self):
        # Redirect only the native notification executable so the test stays off the user's desktop.
        launch = ("import sys; sys.path.insert(0, sys.argv[1]); import app_session; "
                  "app_session.relay.APP = '/usr/bin/true'; app_session.main()")
        with subprocess.Popen([sys.executable, "-IB", "-c", launch, str(relay.CODE)],
                              stdin=subprocess.PIPE, env=self.environment, cwd=self.project) as session:
            try:
                self.wait_for(lambda: (self.file.parent / "relay.wake").exists(), "The app did not create its wake FIFO")
                self.cli([relay.__file__, "--send-chat"], json.dumps(
                    {"project": str(self.project), "thread": "test", "mode": "address-codex", "body": "FROM_APP"}))
                expected = [(relay.USER, relay.CODEX, "FROM_APP", True),
                            (relay.CODEX, relay.USER, "codex answered FROM_APP", False)]
                self.wait_for(lambda: self.deliveries() == expected, "The app did not deliver the direct reply")
                self.assertEqual((self.project / "codex.calls").read_text().splitlines(), ["FROM_APP"])
                self.assertFalse((self.project / "claude.calls").exists())
            finally:
                session.stdin.close()
                try:
                    session.wait(timeout=10)
                except subprocess.TimeoutExpired:
                    session.kill()
                    raise
        self.assertEqual(session.returncode, 0)

    def test_same_thread_conversation_while_codex_is_working(self):
        launch = ("import sys; sys.path.insert(0, sys.argv[1]); import app_session; "
                  "app_session.relay.APP = '/usr/bin/true'; app_session.main()")
        with subprocess.Popen([sys.executable, "-IB", "-c", launch, str(relay.CODE)],
                              stdin=subprocess.PIPE, env=self.environment, cwd=self.project) as session:
            try:
                self.wait_for(lambda: (self.file.parent / "relay.wake").exists(), "Missing wake FIFO")
                def send(agent, body, **options):
                    self.cli([relay.__file__, "--send-chat"], json.dumps(
                        dict(project=str(self.project), thread="same", mode="address-" + agent, body=body, **options)))
                send("codex", "FROM_APP LONG_TASK", intent="task")
                self.wait_for(lambda: (self.project / "codex.calls").exists(), "Codex did not start")
                send("claude", "FROM_APP CHECK_CONTEXT")
                self.wait_for(lambda: len(self.deliveries()) >= 3, "Claude must respond while Codex is blocked")
                self.assertEqual(self.deliveries()[2][:2], ("claude", "user"))
                self.wait_for(lambda: len(self.deliveries()) == 4, "Missing Codex result")
                self.assertEqual((self.project / "codex.calls").read_text().splitlines(), ["FROM_APP"])
                with closing(sqlite3.connect(self.file)) as db:
                    parents = db.execute("""SELECT json_extract(archive_metadata_json,'$.reply_to')
                        FROM messages WHERE id>2 ORDER BY id""").fetchall()
                    self.assertEqual(parents, [(2,), (1,)])
            finally:
                (self.project / "release").touch()
                session.stdin.close()
                session.wait(timeout=10)
