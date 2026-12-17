import io
import json
from pathlib import Path
import sqlite3
import subprocess
import sys
from types import SimpleNamespace
import tempfile
import unittest
from unittest.mock import patch

import mailbox_relay as relay
import runtime_events as runtime
from localization import tr


class LiveDiscussionCase(unittest.TestCase):
    def setUp(self):
        self.root = Path(self.enterContext(tempfile.TemporaryDirectory())).resolve()
        self.enterContext(patch.object(relay, "ROOT", self.root))
        self.enterContext(patch.object(relay, "MAILBOX", self.root / "mailbox.sqlite3"))
        self.enterContext(patch.object(relay, "notify"))
        self.db = relay.open_mailbox()
        self.addCleanup(self.db.close)
        relay.prepare_project(self.db, self.root, list(relay.NAMES))
        self.request = self.send("Plan", "codex")
        self.activity = sqlite3.connect(self.root / "runtime.sqlite3", isolation_level=None)
        self.addCleanup(self.activity.close)
        runtime.prepare(self.activity)

    def send(self, body, agent="claude", thread="A"):
        return relay.publish_mail(self.db, self.root, relay.USER, [agent], body, thread=thread,
                                  topic="mac-chat-address-" + agent, intent="reply")

    def live(self):
        return relay.LiveDiscussion(lambda: relay.shared_messages(self.db, self.root, "A", self.request))


class LiveDiscussionTests(LiveDiscussionCase):
    def reference(self, thread):
        key = self.send("Prior context", thread=thread)
        return dict(title="Review", text="Snapshot", scope="live", sourceMessageID=key,
                    location=relay.discussion_location(*relay.discussion_address(self.db, key)))

    def submit(self, refs, mode="address-claude", body="Follow Review", thread="A"):
        payload = dict(project=str(self.root), thread=thread, mode=mode, body=body, references=json.dumps(refs))
        with patch.object(sys, "stdin", io.StringIO(json.dumps(payload))), patch.object(relay, "models", dict):
            relay.app_command(self.db, "--send-chat")
        return self.db.execute("SELECT max(id) FROM messages").fetchone()[0]

    def test_follow_only_the_addressed_reference_without_relaunching_a_turn(self):
        ref = self.reference("B")
        request = self.submit([ref], "group-claude+codex", "@Claude Check “Review” @Codex Check formatting")
        self.send("Queued decision", thread="B")

        def answer(agent, prompt, *args, live, **kwargs):
            allowed = agent == relay.CLAUDE
            self.assertEqual("Snapshot" in prompt, allowed)
            turn = runtime.Turn(self.activity, relay.NAMES[agent])
            turn.start(self.root, request, "", False, prompt)
            with live.channel(turn):
                self.assertEqual(live.unread, allowed)
                if allowed:
                    self.assertIn("Queued decision", live.message())
                    self.assertNotIn("Prior context", live.message())
                    self.assertFalse(live.needs_review)
            return "OK"

        with patch.object(relay, "ask", side_effect=answer) as provider:
            relay.handle_chat(self.db, {"cursor": request - 1}, self.root / "state.json", self.root, {})
        self.assertEqual(provider.call_count, 2)
        history = str(relay.shared_messages(self.db, self.root, "A", 999, agent=relay.CLAUDE))
        self.assertNotIn("Snapshot", history)
        self.assertNotIn("Queued decision", history)

    def test_multiple_sources_share_one_budget_and_never_expand_nested_references(self):
        refs = [dict(self.reference(name), title="🔥" * 100) for name in "BCD"]
        sources = relay.live_sources(self.db, self.root, "A", refs)
        for name in "BCD":
            self.send(name + "🧭" * 3000, thread=name)
            self.send(name + '\n"\\' * 3000, thread=name)
            relay.publish_mail(self.db, self.root, relay.USER, [relay.CLAUDE], "Private instructions",
                               thread=name, topic="mac-chat-group-claude+codex", intent="group")
        updates = relay.reference_updates(self.db, sources)
        self.assertEqual([u["source"] for u in updates], [r["sourceMessageID"] for r in refs])
        self.assertLessEqual(len(json.dumps(updates, ensure_ascii=False).encode()), 1600)
        self.assertEqual([m["text"][0] for u in updates for m in u["messages"]], list("BBCCDD"))
        self.assertEqual(relay.reference_updates(self.db, sources), [])
        source = self.reference("E")
        nested = dict(title="Nested", scope="passage", text="Never forward this")
        self.submit([nested], body="Public text", thread="E")
        updates = relay.reference_updates(self.db, relay.live_sources(self.db, self.root, "A", [source]))
        self.assertIn("Public text", str(updates))
        self.assertNotIn("Never forward this", str(updates))

    def test_live_source_uses_the_active_claude_and_codex_channels(self):
        for agent in ("Claude Code", "Codex"):
            sources = relay.live_sources(self.db, self.root, "A", [self.reference("B")])
            turn = runtime.Turn(self.activity, agent)
            turn.start(self.root, self.request, "", False, agent)
            live = turn.live = self.live()
            live.read_references = lambda: relay.reference_updates(self.db, sources)
            with self.subTest(agent=agent), live.channel(turn):
                if agent == "Claude Code":
                    channel = runtime.ClaudeInput(turn)
                else:
                    channel = runtime.CodexInput(turn, self.root, "", None, True, {}, None, None)
                    channel.active, channel.thread = "turn", "thread"
                self.send("Release moved to Friday", thread="B")
                live.next_reference_check = 0
                live.refresh(force=True)
                channel.push()
                packet = json.loads(channel.outgoing)
                self.assertIn("Release moved to Friday", str(packet))
                channel.outgoing.clear()
                if agent == "Claude Code":
                    channel.receive(packet)
                else:
                    self.assertEqual(packet["method"], "turn/steer")
                    channel.receive({"id": packet["id"], "result": {"turnId": "turn"}})
                self.assertFalse(live.unread)
                self.send("Local request")
                live.refresh(force=True)
                channel.push()
                self.assertNotIn(b"Friday", channel.outgoing)
                self.assertIn(b"Local request", channel.outgoing)

    def codex_after_read(self, *, edits=False):
        turn = runtime.Turn(self.activity, "Codex")
        turn.start(self.root, None, "", False, "Read")
        live = turn.live = self.live()
        self.enterContext(live.channel(turn))
        channel = runtime.CodexInput(turn, self.root, "", None, edits, {}, None, None)
        channel.active, channel.thread = "turn", "thread"
        channel.receive({"method": "item/completed", "params": {
            "threadId": "thread", "turnId": "turn",
            "item": {"id": "read", "type": "commandExecution", "status": "completed"}}})
        live.read_references = lambda: [dict(kind="reference", title="Board", text="Friday")]
        return channel

    def test_codex_delivers_reference_at_next_command_or_answer(self):
        for kind in ("commandExecution", "agentMessage"):
            with self.subTest(kind=kind):
                channel = self.codex_after_read()
                channel.live.refresh(force=True)
                channel.push()
                self.assertFalse(channel.outgoing)
                channel.receive({"method": "item/started", "params": {
                    "threadId": "thread", "turnId": "turn", "item": {"id": "next", "type": kind}}})
                channel.push()
                packet = json.loads(channel.outgoing)
                self.assertEqual(packet["method"], "turn/steer")
                self.assertIn("Friday", str(packet))
                channel.receive({"id": packet["id"], "result": {"turnId": "turn"}})
                self.assertFalse(channel.live.unread)

    def test_codex_reference_wait_is_bounded_even_with_overlapping_reads(self):
        with patch("time.monotonic", return_value=10) as clock:
            channel = self.codex_after_read()
            clock.return_value = 11
            channel.live.refresh(force=True)
            channel.push()
            clock.return_value = 13.2
            channel.push()
            self.assertFalse(channel.outgoing)
            channel.receive({"method": "item/completed", "params": {
                "threadId": "thread", "turnId": "turn",
                "item": {"id": "other", "type": "commandExecution", "status": "completed"}}})
            clock.return_value = 14
            channel.push()
            self.assertIn("Friday", str(json.loads(channel.outgoing)))

    def test_local_message_releases_pending_codex_reference_immediately(self):
        channel = self.codex_after_read()
        channel.live.refresh(force=True)
        channel.push()
        self.assertFalse(channel.outgoing)
        self.send("Stop immediately", agent="codex")
        channel.live.refresh(force=True)
        channel.push()
        packet = json.loads(channel.outgoing)
        self.assertIn("Stop immediately", str(packet))
        self.assertIn("Friday", str(packet))

    def test_codex_never_holds_a_reference_when_edits_are_allowed(self):
        channel = self.codex_after_read(edits=True)
        channel.live.refresh(force=True)
        channel.push()
        self.assertIn("Friday", str(json.loads(channel.outgoing)))

    def test_acp_late_receipt_for_local_update_does_not_restart_for_a_reference(self):
        channel = self.open_acp("Gemini", steer=True)
        self.send("Local decision")
        channel.live.refresh(force=True)
        channel.push()
        steer = json.loads(channel.outgoing)
        channel.outgoing.clear()
        channel.live.read_references = lambda: [dict(kind="reference", title="Review", text="Decision")]
        channel.live.refresh(force=True)
        channel.receive({"id": channel.sequence, "result": {"stopReason": "end_turn"}})
        channel.receive({"id": steer["id"], "result": {"outcome": "injected"}})
        self.assertTrue(channel.done)
        self.assertFalse(channel.outgoing)
        self.assertTrue(channel.live.unread)
        self.assertFalse(channel.live.needs_review)

    def test_reject_invalid_live_sources(self):
        ref = self.reference("B")
        other = self.root / "other"
        other.mkdir()
        relay.prepare_project(self.db, other, [relay.CLAUDE])
        key = relay.publish_mail(self.db, other, relay.USER, [relay.CLAUDE], "secret", thread="B",
                                 topic="mac-chat-address-claude", intent="reply")
        foreign = dict(ref, sourceMessageID=key, location=relay.discussion_location(*relay.discussion_address(self.db, key)))
        for invalid in ([self.reference("A")], [foreign], [dict(ref, location=foreign["location"])],
                        [dict(ref, replyAgent="Codex")], [dict(ref, text="😀" * 300)], [ref] * 4):
            with self.subTest(invalid=invalid), self.assertRaises(ValueError):
                self.submit(invalid)

    def test_live_bursts_are_bounded_and_do_not_displace_local_corrections(self):
        sources = relay.live_sources(self.db, self.root, "A", [self.reference("B")])
        live = self.live()
        live.read_references = lambda: relay.reference_updates(self.db, sources)
        turn = runtime.Turn(self.activity, "Codex")
        turn.start(self.root, self.request, "", False, "Work")
        with live.channel(turn):
            self.send("Elsewhere", thread="C")
            for n in range(50):
                key = self.send(f"Decision {n}: " + "😀" * 5000, thread="B")
            relay.publish_mail(self.db, self.root, relay.CLAUDE, [relay.USER], "Approved", parent=key)
            relay.publish_mail(self.db, self.root, relay.CLAUDE, [relay.CODEX], "Internal", thread="B",
                               topic="cue-peer-internal", intent="peer")
            live.next_reference_check = 0
            live.refresh(force=True)
            message = live.message()
            self.assertIn("Decision 49", message)
            self.assertIn("Approved", message)
            for excluded in ("Decision 20", "Elsewhere", "Internal"):
                self.assertNotIn(excluded, message)
            self.assertFalse(live.unconfirmed_messages)
            live.acknowledge(live.revision)
            for n in range(4):
                self.send(f"Correction {n}", thread="B")
                live.refresh(force=True)
                self.assertFalse(live.unread)
                live.next_reference_check = 0
                live.refresh(force=True)
                self.assertEqual(live.unread, n < 2)
                live.acknowledge(live.revision)
            self.assertLessEqual(len(json.dumps(live.updates, ensure_ascii=False).encode()), 5000)
            self.send("Local decision")
            live.refresh(force=True)
            self.assertTrue(live.needs_review)
            self.assertEqual([row["text"] for row in live.unconfirmed_messages], ["Local decision"])

    def test_acp_reference_alone_never_adds_a_prompt(self):
        channel = self.open_acp("Gemini", steer=False)
        channel.live.read_references = lambda: [dict(kind="reference", title="Review", text="Decision")]
        channel.live.refresh(force=True)
        channel.push()
        channel.receive({"id": channel.sequence, "result": {"stopReason": "end_turn"}})
        self.assertTrue(channel.done)
        self.assertFalse(channel.outgoing)

    def test_in_app_peer_can_follow_the_thread_but_an_external_ticket_cannot(self):
        self.send("Shared context")
        for origin in (self.request, None):
            task = relay.mail_store.publish(self.db, self.root, "codex", ["claude"], "Review",
                                           topic="cue-peer-" + str(origin), thread="A", origin_request=origin)
            with patch.object(relay, "ask", return_value="OK") as provider:
                relay.deliver_external(self.db, task)
                self.assertEqual("Shared context" in provider.call_args.args[1], origin is not None)
                self.assertEqual(provider.call_args.kwargs["live"] is not None, origin is not None)

    def test_acp_updates_continue_one_process_and_session_without_replaying_work(self):
        for agent in ("gemini", "cursor", "grok", "deepseek", "opencode"):
            project = self.root / agent
            project.mkdir()
            relay.prepare_project(self.db, project, [agent, "claude"])
            provider = project / agent
            provider.write_text(f"#!{sys.executable}\n" + """
import json, sys
from pathlib import Path
agent = Path(sys.argv[0]).name
assert ("--experimental-acp" in sys.argv if agent == "gemini" else sys.argv[1:] == ["acp"])
mode = "ask" if agent == "cursor" else "plan"
models = ["other/model", "xai/grok-4", "deepseek/deepseek-chat"]
config = [{"id":"mode","currentValue":"build","options":[{"value":mode}]},
          {"id":"model","currentValue":models[0],"options":[{"value":m} for m in models]}]
def emit(**event):
    print(json.dumps(dict(jsonrpc="2.0", **event)), flush=True)
def update(session, text):
    emit(method="session/update", params={"sessionId":session, "update":{
        "sessionUpdate":"agent_message_chunk", "content":{"type":"text", "text":text}}})
step = 0
for line in sys.stdin:
    msg = json.loads(line)
    method, params = msg["method"], msg["params"]
    if method == "initialize":
        Path("started").touch(exist_ok=False)
        result = {"protocolVersion":1}
    elif method == "session/new":
        Path("session").touch(exist_ok=False)
        result = {"sessionId":"active","configOptions":config}
    elif method == "session/set_config_option":
        assert params["sessionId"] == "active"
        next(c for c in config if c["id"] == params["configId"])["currentValue"] = params["value"]
        result = {"configOptions":config}
    else:
        assert method == "session/prompt" and params["sessionId"] == "active"
        assert agent == "gemini" or config[0]["currentValue"] == mode
        assert config[1]["currentValue"] == {"grok":models[1],"deepseek":models[2]}.get(agent,models[0])
        text = params["prompt"][0]["text"]
        step += 1
        assert text.startswith("Check") == (step == 1)
        if step == 1:
            Path("ready").touch()
            update("active", "stale draft")
        elif step == 2:
            assert "Friday" in text and "Correction" in text
            update("active", "CUE_CONTINUE")
        else:
            assert step == 3 and "Friday" not in text
            update("unrelated", "ignored")
            update("active", "Friday")
        result = {"stopReason":"end_turn"}
    emit(id=msg["id"], result=result)
""")
            provider.chmod(0o700)
            ready = project / "ready"
            def read():
                if ready.exists() and not (project / "sent").exists():
                    (project / "sent").touch()
                    for text in ("Friday", "Correction"):
                        relay.publish_mail(self.db, project, "user", ["claude"], text,
                                           thread="A", topic="mac-chat-address-claude", intent="reply")
                return relay.shared_messages(self.db, project, "A", self.request)

            live = relay.LiveDiscussion(read)
            with patch.dict(runtime.BY_NAME, {relay.NAMES[agent]: SimpleNamespace(command=str(provider))}):
                answer = relay.ask(agent, "Check", {}, cwd=project, request_id=self.request, live=live)
            self.assertEqual(answer, "Friday")
            self.assertTrue(live.confirmed)

    def open_acp(self, agent, steer=False):
        turn = runtime.Turn(self.activity, agent)
        turn.start(self.root, None, "", False, "test")
        live = turn.live = self.live()
        self.enterContext(live.channel(turn))
        channel = runtime.ACPInput(turn, self.root, "", runtime.Progress(self.root, "cue_test"))
        channel.start("Assignment")
        channel.receive({"id": 1, "result": {"protocolVersion": 1, "_meta": {"steering": {"supported": steer}}}})
        options = [json.loads(line) for line in channel.outgoing.splitlines()]
        self.assertFalse(options[0]["params"]["clientCapabilities"]["fs"]["writeTextFile"])
        self.assertEqual(len(options[1]["params"]["mcpServers"]), 0 if steer else 1)
        channel.receive({"id": 2, "result": {"sessionId": "active"}})
        if agent == "Cursor Agent":
            channel.receive({"id": 3, "result": {}})
        channel.outgoing.clear()
        return channel

    def test_acp_steers_before_end_turn_and_serializes_newer_revisions(self):
        for agent in ("Gemini", "Cursor Agent"):
            channel = self.open_acp(agent, steer=True)
            prompt_id = channel.sequence
            for index in range(2):
                self.send(f"Adapt {index}")
                channel.live.refresh(force=True)
                channel.push()
                channel.push()
                if index:
                    self.assertFalse(channel.outgoing)
                    channel.receive({"id": first, "result": {"outcome": "injected"}})
                    self.assertTrue(channel.live.unread)
                    channel.push()
                steer = json.loads(channel.outgoing)
                channel.outgoing.clear()
                self.assertEqual(steer["method"], "_session/steering")
                self.assertEqual(steer["params"]["sessionId"], "active")
                self.assertEqual(steer["params"]["_meta"]["steering"]["idleBehavior"], "promptRequired")
                self.assertIn(f"Adapt {index}", str(steer))
                if not index:
                    first = steer["id"]
                else:
                    self.assertNotIn("Adapt 0", str(steer))
            channel.receive({"id": steer["id"], "result": {"outcome": "injected"}})
            self.assertFalse(channel.live.unread)
            self.assertFalse(channel.done)
            channel.receive({"id": prompt_id, "result": {"stopReason": "end_turn"}})
            self.assertTrue(channel.done)
            self.assertFalse(channel.outgoing)

    def test_acp_prompt_ending_during_steer_preserves_unconfirmed_updates(self):
        for outcome in ("promptRequired", "injected", "timeout"):
            channel = self.open_acp("Gemini", steer=True)
            self.send("Late correction")
            channel.live.refresh(force=True)
            channel.push()
            request = json.loads(channel.outgoing)
            channel.outgoing.clear()
            channel.receive({"id": channel.sequence, "result": {"stopReason": "end_turn"}})
            self.assertFalse(channel.outgoing)
            if outcome == "timeout":
                channel.settle_by = 0
                channel.push()
            else:
                channel.receive({"id": request["id"], "result": {"outcome": outcome}})
            self.assertEqual(channel.done, outcome == "injected")
            if outcome != "injected":
                self.assertTrue(channel.live.unread)
                fallback = json.loads(channel.outgoing)
                self.assertEqual(fallback["method"], "session/prompt")
                self.assertIn("Late correction", str(fallback))

    def test_progress_tool_delivers_inside_the_original_prompt_and_rejects_foreign_permissions(self):
        for agent in ("Gemini", "Cursor Agent"):
            channel = self.open_acp(agent)
            self.send("Use Friday")
            channel.live.refresh(force=True)
            channel.push()
            self.assertFalse(channel.outgoing)
            once = "proceed_once" if agent == "Gemini" else "allow-once"
            params = {"sessionId": "active", "toolCall": {"kind": "other", "title": "cue_test: cue_report_progress"},
                      "options": [{"kind": "allow_once", "optionId": once},
                                  {"optionId": "proceed_always_server", "name": "Always Allow cue_test"},
                                  {"optionId": "proceed_always_tool", "name": "Always Allow cue_report_progress"}]}
            for session, kind, expected in (("foreign", "other", None), ("active", "edit", None), ("active", "other", once)):
                params["sessionId"] = session
                params["toolCall"]["kind"] = kind
                channel.receive({"method": "session/request_permission", "id": 9, "params": params})
                self.assertEqual(json.loads(channel.outgoing)["result"]["outcome"].get("optionId"), expected)
                channel.outgoing.clear()
            self.assertTrue(channel.live.unread)
            server = channel.progress.server()
            requests = [{"method": "initialize", "params": {"protocolVersion": "2025-06-18"}},
                        {"method": "tools/call", "params": {"name": "cue_report_progress"}}]
            wire = "".join(json.dumps(dict(r, jsonrpc="2.0", id=i)) + "\n" for i, r in enumerate(requests))
            run = subprocess.run([server["command"], *server["args"]], input=wire, text=True,
                                 capture_output=True, check=True, timeout=5)
            result = json.loads(run.stdout.splitlines()[-1])["result"]
            self.assertIn("Use Friday", str(result))
            for session in ("foreign", "active"):
                channel.update({"sessionId": session, "update": {"sessionUpdate": "tool_call_update",
                                "toolCallId": "progress", "status": "completed", "content": result["content"]}})
                self.assertEqual(channel.live.unread, session == "foreign")
            self.assertFalse(channel.progress.path.exists())
            self.assertEqual(channel.steps, 1)
            self.assertFalse(channel.done)

    def test_acp_fails_closed_before_sending_the_prompt_when_model_switch_is_ignored(self):
        turn = runtime.Turn(self.activity, "Grok")
        turn.start(self.root, self.request, "", False, "test")
        channel = runtime.ACPInput(turn, self.root, "")
        channel.start("private prompt")
        config = [{"id": "mode", "currentValue": "plan", "options": [{"value": "plan"}]},
                  {"id": "model", "currentValue": "other/default", "options": [{"value": "xai/grok-4"}]}]
        channel.receive({"id": 1, "result": {"protocolVersion": 1}})
        channel.receive({"id": 2, "result": {"sessionId": "active", "configOptions": config}})
        channel.receive({"id": 3, "result": {"configOptions": config}})
        with self.assertRaises(RuntimeError):
            channel.receive({"id": 4, "result": {"configOptions": config}})
        self.assertNotIn(b"private prompt", channel.outgoing)

    def test_acp_never_grants_new_permissions_or_acknowledges_a_cancelled_step(self):
        turn = runtime.Turn(self.activity, "Gemini")
        turn.start(self.root, self.request, "", False, "test")
        live = turn.live = self.live()
        with live.channel(turn):
            channel = runtime.ACPInput(turn, self.root, "")
            channel.start("Check")
            self.send("Correction")
            channel.receive({"id": 1, "result": {"protocolVersion": 1}})
            channel.receive({"id": 2, "result": {"sessionId": "active"}})
            channel.outgoing.clear()
            channel.receive({"method": "session/request_permission", "id": 3})
            self.assertEqual(json.loads(channel.outgoing)["result"]["outcome"]["outcome"], "cancelled")
            with self.assertRaises(RuntimeError):
                channel.receive({"id": 3, "result": {"stopReason": "cancelled"}})
            self.assertTrue(live.unread)

    def test_native_sessions_push_only_the_delta_and_ignore_outdated_acknowledgements(self):
        for agent in ("Claude Code", "Codex"):
            turn = runtime.Turn(self.activity, agent)
            turn.start(self.root, self.request, "", False, agent)
            live = turn.live = self.live()
            with self.subTest(agent=agent), live.channel(turn):
                if agent == "Claude Code":
                    channel = runtime.ClaudeInput(turn)
                else:
                    channel = runtime.CodexInput(turn, self.root, "", None, True, {}, None, None)
                    channel.active, channel.thread = "turn", "thread"
                self.send("Excluded", thread="B")
                live.refresh(force=True)
                self.assertFalse(live.unread)
                self.send("New information")
                live.refresh(force=True)
                channel.push()
                first = json.loads(channel.outgoing)
                channel.outgoing.clear()
                self.send("Correction")
                live.refresh(force=True)

                def acknowledge(message):
                    if agent == "Claude Code":
                        channel.receive(message)
                    else:
                        channel.receive({"id": message["id"], "result": {"turnId": "turn"}})

                acknowledge(first)
                self.assertTrue(live.unread)
                channel.push()
                channel.push()
                second = json.loads(channel.outgoing)
                self.assertNotIn("Excluded", str(first))
                self.assertIn("New information", str(first))
                self.assertNotIn("New information", str(second))
                self.assertIn("Correction", str(second))
                acknowledge(second)
                self.assertFalse(live.unread)
                self.assertEqual(self.activity.execute("SELECT COUNT(*) FROM turn_steps WHERE turn_id=? AND title=?",
                    (turn.id, tr("Discussion update received"))).fetchone()[0], 1)

    def test_claude_confirms_each_delta_even_when_receipts_arrive_out_of_order(self):
        turn = runtime.Turn(self.activity, "Claude Code")
        turn.start(self.root, self.request, "", False, "test")
        live = turn.live = self.live()
        with live.channel(turn):
            channel = runtime.ClaudeInput(turn)
            messages = []
            for text in ("First", "Second"):
                self.send(text)
                live.refresh(force=True)
                channel.push()
                messages.append(json.loads(channel.outgoing))
                channel.outgoing.clear()
            channel.receive(messages[1])
            self.assertTrue(live.unread)
            self.assertEqual([row["text"] for row in live.received], ["Second"])
            channel.receive(messages[0])
            self.assertFalse(live.unread)

    def active_claude(self):
        turn = runtime.Turn(self.activity, "Claude Code")
        turn.start(self.root, self.request, "", False, "verify")
        turn.live = self.live()
        self.enterContext(turn.live.channel(turn))
        channel = runtime.ClaudeInput(turn)
        channel.start("verify")
        initial = json.loads(channel.outgoing)
        channel.outgoing.clear()
        self.assertNotIn("priority", initial)
        channel.receive(initial)
        return channel

    def claude_update(self, channel, text, agent="claude"):
        self.send(text, agent=agent)
        channel.live.refresh(force=True)
        channel.push()
        packet = json.loads(channel.outgoing)
        channel.outgoing.clear()
        return packet

    def test_claude_live_reference_preempts_draft_and_preserves_receipts_and_usage(self):
        channel = self.active_claude()
        sources = relay.live_sources(self.db, self.root, "A", [self.reference("B")])
        channel.live.read_references = lambda: relay.reference_updates(self.db, sources)
        self.send("Use Friday", thread="B")
        channel.live.refresh(force=True)
        channel.push()
        packet = json.loads(channel.outgoing)
        channel.outgoing.clear()
        self.assertEqual(packet.get("priority"), "now")
        self.assertNotIn("origin", packet)
        self.assertTrue(packet["client_composed"])
        self.assertIn("Use Friday", str(packet))
        partial = dict(type="result", subtype="success", uuid="partial", usage=dict(input_tokens=12))
        channel.receive(partial)
        self.assertFalse(channel.done)
        self.assertTrue(channel.live.unread)
        channel.receive(packet)
        self.assertFalse(channel.live.unread)
        self.assertIsNone(channel.turn.result)
        second = self.claude_update(channel, "Confirm timing")
        self.assertNotIn("priority", second)
        self.assertNotIn("Use Friday", str(second))
        channel.receive(second)
        channel.receive(dict(type="result", subtype="success", uuid="final", result="Friday",
                             usage=dict(input_tokens=7)))
        self.assertTrue(channel.done)
        self.assertEqual(channel.turn.result["result"], "Friday")
        self.assertEqual(self.activity.execute("SELECT input_tokens FROM turns").fetchone()[0], 19)

    def test_claude_never_interrupts_active_tools_or_other_agents_assignments(self):
        channel = self.active_claude()
        unrelated = self.claude_update(channel, "For Codex", agent="codex")
        self.assertNotIn("priority", unrelated)
        channel.receive(unrelated)
        for key in ("one", "two"):
            channel.receive(dict(type="assistant", message=dict(content=[
                dict(type="tool_use", id=key, name="Edit", input={})])))
        for key in ("one", "two"):
            queued = self.claude_update(channel, "During " + key)
            self.assertNotIn("priority", queued)
            channel.receive(queued)
            channel.receive(dict(type="user", message=dict(content=[
                dict(type="tool_result", tool_use_id=key)])))
        self.assertEqual(self.claude_update(channel, "Correction").get("priority"), "now")

    def test_claude_missing_priority_receipt_drains_without_retrying_the_action(self):
        channel = self.active_claude()
        self.claude_update(channel, "Correction")
        channel.receive(dict(type="result", subtype="success", result="Draft"))
        with patch("agents.live_input.time.monotonic", return_value=float("inf")):
            channel.push()
        self.assertTrue(channel.done)
        self.assertFalse(channel.outgoing)
        self.assertTrue(channel.live.needs_review)

    def test_claude_keeps_normal_delivery_after_structured_output(self):
        channel = self.active_claude()
        channel.turn.structured_output = {"message": "Draft"}
        update = self.claude_update(channel, "Late correction")
        self.assertNotIn("priority", update)
        channel.receive(dict(type="result", subtype="success", result="Draft"))
        self.assertTrue(channel.done)
        self.assertTrue(channel.live.needs_review)
        channel.receive(update)
        channel.receive(dict(type="result", subtype="success", structured_output={"message": "Corrected"}))
        self.assertEqual(channel.turn.result["structured_output"]["message"], "Corrected")
        self.assertFalse(channel.live.needs_review)

    def test_claude_priority_does_not_hide_an_execution_error(self):
        channel = self.active_claude()
        packet = self.claude_update(channel, "Correction")
        self.assertEqual(packet["priority"], "now")
        channel.receive(dict(type="result", subtype="error_during_execution", is_error=True))
        self.assertTrue(channel.done)
        self.assertTrue(channel.turn.error)
        self.assertTrue(channel.live.unread)

    def test_steering_a_finished_turn_requires_draft_verification(self):
        turn = runtime.Turn(self.activity, "Codex")
        turn.start(self.root, self.request, "", False, "test")
        live = turn.live = self.live()
        with live.channel(turn):
            channel = runtime.CodexInput(turn, self.root, "", None, False, {}, None, None)
            channel.active, channel.thread = "original", "thread"
            self.send("Too late")
            live.refresh(force=True)
            channel.push()
            request = json.loads(channel.outgoing)
            channel.receive({"id":request["id"], "error":{"message":"Turn no longer active"}})
            self.assertTrue(live.unread)
            channel.receive({"method":"turn/completed","params":{"threadId":"thread",
                             "turn":{"id":"different","status":"completed"}}})
            self.assertFalse(channel.done)

    def test_decisions_refresh_even_without_a_new_message_id(self):
        other = self.send("Pick a window")
        turn = runtime.Turn(self.activity, "Claude Code")
        turn.start(self.root, other, "", False, "choice")
        live = self.live()
        with live.channel(turn):
            self.activity.execute("INSERT INTO chat_questions(turn_id,parent,payload,created) VALUES(?,?,?,1)",
                                  (turn.id, other, json.dumps({"title": "When?"})))
            live.refresh(force=True)
            self.assertIn("When?", live.message())
            version = live.revision
            self.activity.execute("UPDATE chat_questions SET response='Friday' WHERE turn_id=?", (turn.id,))
            live.refresh(force=True)
            self.assertNotEqual(live.revision, version)
            self.assertIn("Friday", live.message())

    def test_read_only_catch_up_survives_failure_without_repeating_the_edit(self):
        job = self.root / "job.json"
        relay.save({"cursor": 0, "target": self.request}, job)
        calls = []

        def invoke(root, turn, prompt, *args, **kwargs):
            calls.append(kwargs["project_edits"])
            if len(calls) == 1:
                self.send("Use Friday")
                return "Draft from the writer"
            self.assertIn("Use Friday", prompt)
            self.assertIn("Draft from the writer", prompt)
            self.assertFalse(kwargs["peer_messages"])
            if len(calls) == 2:
                raise RuntimeError("Unavailable")
            return "Reviewed"

        with patch.object(runtime, "invoke", side_effect=invoke):
            relay.process(self.db, job, {}, relay.handle_chat, self.root, {})
            retry = json.loads(job.read_text())
            self.assertEqual(retry["error_agent"], "Codex")
            self.assertEqual(retry["draft"], "Draft from the writer")
            with patch.object(relay.time, "time", return_value=retry["retry_after"]):
                relay.process(self.db, job, {}, relay.handle_chat, self.root, {})
        self.assertFalse(job.exists())
        self.assertEqual(calls, [True, False, False])
        self.assertEqual(relay.message(self.db, "codex", "user", "1", (), self.root)[2], "Reviewed")
