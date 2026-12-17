"""One Agent Client Protocol session per Cue assignment, including its corrections."""
import json
import secrets
import time

from agents.catalog import MODEL_PREFIXES, accepts_model
from agents.live_input import LiveInput, text_input
from localization import tr
from planning import step_assignments


CLIENTS = {
    "Gemini": ("--experimental-acp", "--approval-mode", "default", "--allowed-tools", "read_file",
               "--allowed-mcp-server-names", "cue-no-servers", "--extensions", "none"),
    "Cursor Agent": ("acp",),
    "OpenCode": ("acp",),
    **{name: ("acp",) for name in MODEL_PREFIXES},
}

# Never overlap session/prompt. Only a negotiated steering request may run beside it.
CHECKPOINT = "CUE_CONTINUE"
STEPS = tr("Work in read-only mode. Cue automatically supplies changes to the discussion. "
           "For a multi-step task, finish one meaningful step at a time. If more work remains after a step, "
           "reply with CUE_CONTINUE alone. Cue will immediately continue this same session. "
           "When finished, give the complete answer. Ask for user input only if needed.")


def values(options):
    for option in options:
        if isinstance(option.get("value"), str):
            yield option["value"]
        elif "options" in option:
            yield from values(option["options"])


class ACPInput(LiveInput):
    def __init__(self, turn, cwd, model, progress=None, plan_thread=None):
        super().__init__(turn)
        self.cwd = str(cwd)
        self.model = model
        self.session = None
        self.sequence = 0
        self.settings = []
        self.expected = {}
        self.chunks = []
        self.answer = ""
        self.steps = 0
        self.last_queued = None
        self.progress = progress
        self.steering = False
        self.inflight = None
        self.settle_by = None
        self.plan_thread = plan_thread
        self.plan_prefix = "CUE_PLAN_" + secrets.token_hex(8) if plan_thread else None

    def request(self, method, **params):
        self.sequence += 1
        self.method = method
        if self.session:
            params["sessionId"] = self.session
        self.queue({"jsonrpc": "2.0", "id": self.sequence, "method": method, "params": params})

    def start(self, prompt):
        self.prompt = prompt
        if self.plan_thread:
            self.prompt += "\n" + tr("Use this exact protocol for shared plan actions, even in read-only mode. "
                "Only Cue can save the checklist. Respond with the session prefix and one JSON object alone. "
                "Wait for Cue’s result before claiming success. Never include the prefix in a normal answer. Examples:\n") + (
                self.plan_prefix + ' {"tool":"ReadSharedPlan","arguments":{}}\n' +
                self.plan_prefix + ' {"tool":"UpdateSharedPlan","arguments":{"revision":0,"add":["Task title"],"changes":[]}}\n' +
                json.dumps({tool["name"]: tool["inputSchema"] for tool in step_assignments.TOOLS}))
        self.startup_deadline = time.monotonic() + 25
        self.request("initialize", protocolVersion=1,
                     clientCapabilities={"fs": {"readTextFile": False, "writeTextFile": False}})

    def push(self):
        if not self.steps and time.monotonic() > self.startup_deadline:
            raise RuntimeError(tr("{0} did not open a session. Check sign-in and ACP support.").format(self.turn.agent))
        if self.settle_by is not None and time.monotonic() >= self.settle_by:
            self.finish_steer(False)
        if (not self.steps or self.done or not self.live or not self.live.unread or self.inflight
                or self.live.revision in (self.sent, self.last_queued)):
            return
        self.last_queued = self.live.revision
        if self.steering:
            # Keep the original request id and method intact. The steer has
            # its own id, and only an explicit injected outcome confirms it.
            self.inflight = (self.live.revision, self.live.updates)
            self.queue({"jsonrpc": "2.0", "id": self.live.revision, "method": "_session/steering",
                        "params": {"sessionId": self.session, "prompt": text_input(self.live.message(self.previous)),
                                   "_meta": {"steering": {"idleBehavior": "promptRequired"}}}})
            self.live.step(tr("Sending the update during execution"), "running")
        elif self.progress:
            self.progress.publish(self.live.message(self.previous))
            self.live.step(tr("Update ready for the next progress report"), "running")
        else:
            self.live.step(tr("Update queued for the next step"), "running")

    def finish_steer(self, injected):
        revision, updates = self.inflight
        self.inflight = None
        if injected:
            self.sent, self.previous = revision, updates
            self.live.acknowledge(revision, updates)
        else:
            self.steering = False
            self.live.step(tr("Update queued for the next step"), "running")
        if self.settle_by is not None:
            self.settle_by = None
            self.advance()

    def configure(self, result):
        self.session = result.get("sessionId")
        if not isinstance(self.session, str) or not self.session:
            raise RuntimeError(tr("Invalid ACP session."))
        self.turn.update(session_id=self.session)
        if self.turn.agent == "Gemini":
            return  # Gemini takes its model on the command line.
        options = {item["id"]: item for item in result.get("configOptions") or []}
        mode = "ask" if self.turn.agent == "Cursor Agent" else "plan"
        if "mode" in options:
            if mode not in values(options["mode"]["options"]):
                raise RuntimeError(tr("Read-only mode unavailable."))
            self.expected["mode"] = mode
            self.settings.append(("session/set_config_option", {"configId": "mode", "value": mode}))
        else:
            self.settings.append(("session/set_mode", {"modeId": mode}))

        model = options.get("model")
        legacy = result.get("models") or {}
        available = list(values(model["options"])) if model else [
            entry["modelId"] for entry in legacy.get("availableModels", [])]
        current = model.get("currentValue") if model else legacy.get("currentModelId")
        selected = self.model or current
        if self.turn.agent in MODEL_PREFIXES:
            matches = [key for key in available if accepts_model(self.turn.agent, key)]
            if not self.model and current not in matches:
                selected = next((key for key in matches if key.endswith("-free")), next(iter(matches), None))
            if selected not in matches:
                raise RuntimeError(tr("Connect a matching model in OpenCode."))
        if selected and selected != current:
            if model:
                if selected not in available:
                    raise RuntimeError(tr("Selected model unavailable."))
                self.settings.append(("session/set_config_option", {"configId": "model", "value": selected}))
            else:
                self.settings.append(("session/set_model", {"modelId": selected}))
        if selected:
            if model:
                self.expected["model"] = selected
            self.turn.update(model=selected)

    def plan_result(self):
        # A fresh prefix prevents quoted replies from another session from
        # being interpreted as tool calls. Only consume a whole, typed reply.
        try:
            request = json.loads(self.answer[len(self.plan_prefix):].strip())
            if not isinstance(request, dict) or set(request) != {"tool", "arguments"}:
                raise ValueError(tr("Invalid plan command."))
            result = step_assignments.call(self.turn.db, self.turn.id, self.plan_thread,
                                           request["tool"], request["arguments"])
            return result["content"][0]["text"]
        except ValueError as error:
            return json.dumps({"error": str(error)})

    def advance(self):
        if self.settings:
            method, params = self.settings.pop(0)
            self.request(method, **params)
            return
        if self.live:
            self.live.refresh(force=True)
        changed = self.live and self.live.unread and self.live.revision != self.sent
        if not self.steps:
            text = self.prompt
        elif self.plan_prefix and self.answer.startswith(self.plan_prefix) and self.steps < 16:
            text = tr("Plan tool result. Continue the assignment using this data:\n") + self.plan_result()
        elif changed and self.live.needs_review:
            text = tr("Continue from the work already done and return the updated answer when ready.")
        elif self.answer == CHECKPOINT:
            text = tr("Continue from the last completed step.")
        elif self.plan_prefix and self.plan_prefix in self.answer:
            raise RuntimeError(tr("Invalid plan command."))
        else:
            self.done = True
            return
        if self.steps >= 16:
            raise RuntimeError(tr("The agent did not finish within the step limit."))
        if changed:
            if self.progress:
                self.progress.clear()
            text += "\n" + self.live.message(self.previous)
            self.sent = self.live.revision
            self.previous = self.live.updates
            self.live.step(tr("Sending the update in the same session"), "running")
        if self.steps == 15:
            text += "\n" + tr("Finish now and report any remaining work.")
        # A disconnect during the next request must never publish an earlier draft.
        self.answer = ""
        self.chunks.clear()
        self.steps += 1
        self.request("session/prompt", prompt=text_input(text))

    def update(self, params):
        if not self.session or params.get("sessionId") != self.session or self.method != "session/prompt":
            return
        update = params.get("update") or {}
        kind = update.get("sessionUpdate")
        if kind == "agent_message_chunk":
            content = update.get("content") or {}
            if content.get("type") == "text":
                self.chunks.append(content["text"])
        elif kind in ("tool_call", "tool_call_update") and update.get("toolCallId"):
            if (self.progress and self.live.unread and self.last_queued == self.live.revision
                    and update.get("status") == "completed"):
                # Only a returned tool result containing this revision proves
                # delivery. A file write or a permission grant proves nothing.
                if any(self.last_queued in json.dumps(update.get(key)) for key in ("content", "rawOutput")):
                    self.sent, self.previous = self.live.revision, self.live.updates
                    self.live.acknowledge(self.sent)
                    self.progress.clear()
            # Never persist raw tool arguments or model thought chunks.
            self.turn.observe_event({"type": "acp.tool", "id": update["toolCallId"],
                                     "kind": update.get("kind"), "status": update.get("status", "in_progress")})

    def receive(self, event):
        method = event.get("method")
        if method:
            if "id" in event:
                reply = {"jsonrpc": "2.0", "id": event["id"]}
                if method == "session/request_permission":
                    params = event.get("params") or {}
                    once = None
                    if self.progress and self.steps and not self.done and params.get("sessionId") == self.session:
                        once = self.progress.permission(self.turn.agent, params)
                        if once:
                            self.live.refresh(force=True)
                            self.push()
                    outcome = {"outcome": "selected", "optionId": once} if once else {"outcome": "cancelled"}
                    reply["result"] = {"outcome": outcome}
                else:
                    reply["error"] = {"code": -32601, "message": "Unsupported client method"}
                self.queue(reply)
            elif method == "session/update":
                self.update(event.get("params") or {})
            return
        if self.inflight and event.get("id") == self.inflight[0]:
            self.finish_steer("error" not in event and (event.get("result") or {}).get("outcome") == "injected")
            return
        if event.get("id") != self.sequence or self.settle_by is not None:
            return
        if "error" in event:
            error = event["error"]
            if error.get("code") == -32000 or "auth" in str(error.get("message", "")).lower():
                raise RuntimeError(tr("Sign-in required"))
            raise RuntimeError(tr("{0} rejected {1}.").format(self.turn.agent, self.method))
        result = event.get("result") or {}
        if self.method == "initialize":
            if result.get("protocolVersion") != 1:
                raise RuntimeError(tr("Unsupported ACP version."))
            capability = (result.get("_meta") or {}).get("steering") or {}
            self.steering = bool(self.live and isinstance(capability, dict) and capability.get("supported") is True)
            if self.steering:
                self.progress = None
                self.prompt += "\n" + tr("Work in read-only mode.")
            else:
                self.prompt += "\n" + STEPS
            if self.progress:
                self.prompt += "\n" + tr("During multi-tool work, call cue_report_progress before the next operation "
                                         "within this step. Apply any attached guidance. Never poll or wait for updates.")
            self.request("session/new", cwd=self.cwd, mcpServers=[self.progress.server()] if self.progress else [])
            return
        if self.method == "session/new":
            self.configure(result)
        elif self.method == "session/set_config_option" and not self.settings:
            actual = {item["id"]: item.get("currentValue") for item in result.get("configOptions") or []}
            if not self.expected.items() <= actual.items():
                raise RuntimeError(tr("The agent did not confirm the requested mode and model."))
        elif self.method == "session/prompt":
            if result.get("stopReason") != "end_turn":
                raise RuntimeError(tr("{0} did not confirm the response.").format(self.turn.agent))
            if self.live:
                self.live.acknowledge(self.sent, self.previous)
            self.answer = "".join(self.chunks).strip()
            if self.inflight:
                # A response can race the steer. Bound the wait and retain
                # unconfirmed input for an ordinary continuation.
                self.settle_by = time.monotonic() + 2
                return
        self.advance()
