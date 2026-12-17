"""Line-delimited input protocols for active Claude Code and Codex sessions."""
import json
import re
import time

from localization import tr


class LiveInput:
    def __init__(self, turn):
        self.turn = turn
        self.live = turn.live
        self.outgoing = bytearray()
        self.done = False
        self.sent = None
        self.previous = []

    def queue(self, message):
        self.outgoing.extend((json.dumps(message, ensure_ascii=False) + "\n").encode())

    def push(self):
        if not self.done and self.live.unread and self.live.revision != self.sent:
            self.sent = self.live.revision
            self.send_update(self.live.message(self.previous))
            self.previous = self.live.updates


class ClaudeInput(LiveInput):
    def __init__(self, turn):
        super().__init__(turn)
        self.pending = {}
        self.started = False
        self.priority_revision = None
        self.drain_by = None

    def start(self, prompt):
        self.send_update(prompt)

    def push(self):
        if self.drain_by is not None:
            # A client that cannot replay the update must still get EOF to drain its queue.
            if time.monotonic() >= self.drain_by:
                self.done = True
            return
        super().push()

    def can_preempt(self, rows):
        # At most one interruption per assignment. Keep tool calls and writes intact.
        if not self.started or self.pending or self.priority_revision or self.turn.structured_output is not None:
            return False
        if any(task["kind"] in ("tool", "background") and task["status"] == "running"
               for task in self.turn.tasks.values()):
            return False
        return any(row["kind"] == "reference" or
                   (row.get("author") == "User" and self.turn.agent in row.get("assigned_to", ()))
                   for row in rows)

    def send_update(self, text):
        packet = {"type": "user", "message": {"role": "user", "content": text}}
        if self.sent:
            rows = [row for row in self.live.updates if row not in self.previous]
            packet["client_composed"] = True
            if self.can_preempt(rows):
                packet["priority"] = "now"
                self.priority_revision = self.sent
                self.live.step(tr("Sending the update before Claude finishes drafting"), "running")
            self.pending[self.sent] = rows
        self.queue(packet)

    def receive(self, event):
        if event.get("type") in ("user", "assistant"):
            self.started = True
        if event.get("type") == "user" and self.pending:
            content = (event.get("message") or {}).get("content")
            if isinstance(content, list):
                content = "\n".join(b.get("text", "") for b in content if b.get("type") == "text")
            if isinstance(content, str):
                for revision in tuple(self.pending):
                    if revision in content:
                        self.live.acknowledge(revision, self.pending.pop(revision))
                        if revision == self.priority_revision:
                            self.drain_by = None
                            self.turn.result = None
                            self.turn.structured_output = None
        self.turn.observe_event(event)
        if event.get("type") == "result" and self.turn.result is event:
            # Claude reports usage for the interrupted draft before echoing the update.
            if not self.turn.error and self.priority_revision in self.pending and self.drain_by is None:
                self.drain_by = time.monotonic() + 5
            else:
                self.done = True


def text_input(text):
    return [{"type": "text", "text": text}]


class CodexInput(LiveInput):
    def __init__(self, turn, cwd, model, session, edits, servers, schema, plugin):
        super().__init__(turn)
        self.cwd = str(cwd)
        self.thread = session
        self.active = None
        self.model = model
        self.sandbox = "workspace-write" if edits else "read-only"
        self.servers = servers
        self.schema = schema
        self.plugin = plugin
        self.answer = ""
        self.pending = {}
        self.sequence = 4
        self.between_commands = False
        self.reference_deadline = None

    def request(self, number, method, params):
        self.queue({"id": number, "method": method, "params": params})

    def start(self, prompt):
        self.prompt = prompt
        self.request(1, "initialize", {"clientInfo": {"name": "cue", "version": "1"}, "capabilities": {}})

    def open_thread(self, settings):
        # app-server has no exec --ignore-user-config flag. Explicitly disable
        # inherited servers and plugins, keeping only Cue's scoped capabilities.
        servers = {name: {"enabled": False} for name in settings.get("mcp_servers") or {}}
        servers.update(self.servers)
        plugins = {name: {"enabled": False} for name in settings.get("plugins") or {} if name != self.plugin}
        config = {"mcp_servers": servers, "plugins": plugins, "web_search": "disabled",
                  "sandbox_workspace_write": {"network_access": False, "writable_roots": []}}
        params = {"cwd": self.cwd, "approvalPolicy": "never", "sandbox": self.sandbox,
                  "config": config, "modelProvider": "openai"}
        if self.model:
            params["model"] = self.model
        if self.thread:
            params["threadId"] = self.thread
        self.request(3, "thread/resume" if self.thread else "thread/start", params)

    def push(self):
        if not self.active or self.pending:
            return
        # Steering during generation can discard a model call. For linked context
        # only, prefer the next tool start, without holding up local decisions.
        if self.between_commands and self.live.unread and not self.live.needs_review:
            now = time.monotonic()
            if self.reference_deadline is None:
                self.reference_deadline = now + 3
            if now < self.reference_deadline:
                return
        self.reference_deadline = None
        super().push()

    def send_update(self, text):
        self.sequence += 1
        self.pending[self.sequence] = self.sent
        self.request(self.sequence, "turn/steer", {"threadId": self.thread, "expectedTurnId": self.active,
                                                  "input": text_input(text)})

    def receive(self, event):
        number, method = event.get("id"), event.get("method")
        if method and number is not None:
            # Never grant a new permission on a background turn.
            self.queue({"id": number, "error": {"code": -32601, "message": "Unavailable in Cue"}})
            return
        if number is not None:
            result = event.get("result") or {}
            if number in self.pending:
                revision = self.pending.pop(number)
                if result.get("turnId") == self.active:
                    self.live.acknowledge(revision, self.previous)
                else:
                    self.previous = []
                # A closed turn refuses steering. The saved draft gets a read-only check.
                return
            if "error" in event:
                raise RuntimeError(tr("Codex could not start the live discussion."))
            if number == 1:
                self.queue({"method": "initialized"})
                self.request(2, "config/read", {"cwd": self.cwd})
            elif number == 2:
                self.open_thread(result["config"])
            elif number == 3:
                thread = result["thread"]["id"]
                if self.thread and thread != self.thread:
                    raise RuntimeError(tr("Codex did not confirm the response."))
                self.thread = thread
                self.turn.update(session_id=thread)
                params = {"threadId": thread, "input": text_input(self.prompt)}
                if self.schema:
                    params["outputSchema"] = self.schema
                self.request(4, "turn/start", params)
            elif number == 4:
                self.active = result["turn"]["id"]
            return

        params = event.get("params") or {}
        if not self.thread or params.get("threadId") != self.thread:
            return
        if method == "turn/completed":
            finished = params["turn"]
            if finished["id"] != self.active:
                return
            self.done = True
            if finished["status"] == "completed":
                self.turn.codex_done = True
            else:
                self.turn.observe_event({"type": "turn.failed", "error": finished.get("error")})
        elif params.get("turnId") == self.active:
            if method == "thread/tokenUsage/updated":
                usage = params["tokenUsage"]["total"]
                self.turn.usage({"input_tokens": usage.get("inputTokens"), "output_tokens": usage.get("outputTokens"),
                                 "cached_input_tokens": usage.get("cachedInputTokens")})
            elif method == "turn/plan/updated":
                self.turn.observe_event({"type": "item.updated", "item": {
                    "type": "todo_list", "id": "plan",
                    "items": [{"text": step["step"], "completed": step["status"] == "completed"}
                              for step in params.get("plan", [])]}})
            elif method in ("item/started", "item/completed"):
                item = params["item"]
                if self.sandbox == "read-only":
                    if method == "item/completed" and item["type"] == "commandExecution":
                        self.between_commands = True
                    elif method == "item/started" and item["type"] in ("commandExecution", "agentMessage"):
                        self.between_commands = False
                        # The start and completion can arrive in the same read.
                        self.push()
                if item["type"] == "agentMessage" and method == "item/completed":
                    self.answer = item.get("text", "").strip()
                else:
                    # Reuse exec's activity and skill observation logic.
                    mapped = {re.sub(r"([A-Z])", r"_\1", k).lower(): v for k, v in item.items()}
                    mapped["type"] = re.sub(r"([A-Z])", r"_\1", item["type"]).lower()
                    if mapped.get("status") == "inProgress":
                        mapped["status"] = "running"
                    self.turn.observe_event({"type": method.replace("/", "."), "item": mapped})
