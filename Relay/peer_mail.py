"""MCP stdio tools for exchanging messages from an external Claude or Codex session."""
import argparse
from contextlib import closing
import hashlib
import json
import os
from pathlib import Path
import re
import secrets
import sqlite3
import sys
import time

sys.path.insert(0, str(Path(__file__).resolve().parent))  # Clients launch Python with -I.
import mail_store
from localization import tr
import mailbox_relay as relay


PROTOCOLS = ("2025-11-25", "2025-06-18", "2024-11-05")
AGENTS = {"claude": relay.CLAUDE, "codex": relay.CODEX}
TOPIC = "cue-peer-"
SEND = "send_peer_message"
AWAIT = "await_peer_reply"
READ = "read_shared_discussion"


def tools_for(project, origin=None):
    path = {"type": "string", "description": "Absolute path of the project in this conversation."}
    definitions = [
        (SEND, "Send a read-only request to the other agent. Keep the returned ticket and call "
         "await_peer_reply in this conversation until answered or failed.",
         {"body": {"type": "string", "minLength": 1}, "subject": {"type": "string", "minLength": 1}}, "body"),
        (AWAIT, "Get the reply to a previously sent ticket. If pending, call again with the same ticket. "
         "A ticket remains available after reconnecting.",
         {"ticket": {"type": "string", "pattern": "^[0-9a-f]{32}$"},
          "timeout_seconds": {"type": "integer", "minimum": 0, "maximum": 30, "default": 20}}, "ticket"),
    ]
    if origin is not None:
        definitions.append((READ, "Read recent messages in this shared discussion. Only your assigned request requires a reply.",
                            {}, None))
    return [{"name": name, "description": description,
             "inputSchema": {"type": "object", "properties": dict(fields, project=path),
                             "required": ([argument] if argument else []) + ([] if project else ["project"]),
                             "additionalProperties": False}} for name, description, fields, argument in definitions]


def project_for(configured, supplied):
    if supplied is None and configured is not None:
        return configured
    if not isinstance(supplied, str) or not Path(supplied).is_absolute():
        raise ValueError("Provide the absolute project directory.")
    project = Path(supplied).resolve()
    if not project.is_dir() or (configured is not None and project != configured):
        raise ValueError("This project directory is unavailable to this server.")
    return project


def wake(request_id):
    try:
        relay.wake_external_relay(request_id)
        return {}
    except (OSError, RuntimeError):
        # Publication has committed. Return the ticket even when launching the worker fails.
        return {"detail": "The request was saved. Call await_peer_reply to restart delivery."}


def await_reply(db, project, sender, recipient, ticket, timeout, origin=None):
    if not isinstance(ticket, str) or not re.fullmatch(r"[a-f0-9]{32}", ticket):
        raise ValueError("Invalid request ticket.")
    if type(timeout) is not int or not 0 <= timeout <= 30:
        raise ValueError("timeout_seconds must be an integer from 0 to 30.")
    request = relay.message(db, sender, recipient,
                            "m.topic=? AND json_extract(m.archive_metadata_json,'$.reply_to') IS NULL",
                            (TOPIC + ticket,), project)
    if request and origin is not None:
        owner = db.execute("SELECT json_extract(archive_metadata_json,'$.cue_request') FROM messages WHERE id=?",
                           (request[0],)).fetchone()[0]
        if owner != origin:
            request = None
    if not request:
        raise ValueError("Unknown request ticket for this agent and project.")
    request_id = request[0]
    deadline = time.monotonic() + timeout
    started = False
    while True:
        reply = relay.message(db, recipient, sender, "json_extract(m.archive_metadata_json,'$.reply_to')=?",
                              (request_id,), project)
        if reply:
            mail_store.mark_read(db, project, sender, reply[0])
            return {"ticket": ticket, "status": "answered", "reply": reply[2]}
        failure = db.execute("SELECT detail FROM peer_failures WHERE request_id=?", (request_id,)).fetchone()
        if failure:
            return {"ticket": ticket, "status": "failed", "detail": failure[0]}
        if not started:
            warning = wake(request_id)
            if warning:
                return {"ticket": ticket, "status": "pending", **warning}
            started = True
        remaining = deadline - time.monotonic()
        if remaining <= 0:
            return {"ticket": ticket, "status": "pending"}
        time.sleep(min(0.25, remaining))


def call(name, arguments, configured, sender, ticket, origin=None):
    if not isinstance(arguments, dict):
        raise ValueError("Expected tool arguments.")
    project = project_for(configured, arguments.get("project"))
    recipient = relay.CODEX if sender == relay.CLAUDE else relay.CLAUDE
    if name == READ and origin is not None and not arguments.keys() - {"project"}:
        with closing(relay.open_mailbox()) as db:
            incoming = relay.message(db, relay.USER, sender,
                "m.id=? AND m.topic GLOB 'mac-chat-address-*' AND json_extract(m.archive_metadata_json,'$.cue_intent') IS NOT NULL",
                (origin,), project)
            if not incoming:
                raise ValueError(tr("The originating request is unavailable to this agent."))
            return {"request": origin, "messages": relay.shared_messages(db, project, incoming[3], origin)}
    if name == AWAIT:
        if arguments.keys() - {"ticket", "timeout_seconds", "project"}:
            raise ValueError("Unexpected await_peer_reply argument.")
        with closing(relay.open_mailbox()) as db:
            return await_reply(db, project, sender, recipient, arguments.get("ticket"),
                               arguments.get("timeout_seconds", 20), origin)
    if name != SEND or arguments.keys() - {"body", "subject", "project"}:
        raise ValueError("Unknown tool or send_peer_message argument.")
    body = arguments.get("body")
    subject = arguments.get("subject", tr("Request from {0}").format(relay.NAMES[sender]))
    if any(not isinstance(value, str) or not value.strip() for value in (body, subject)):
        raise ValueError("Provide a non-empty message and subject.")
    with closing(relay.open_mailbox()) as db:
        thread = TOPIC + ticket
        intent = None
        if origin is not None:
            incoming = relay.message(db, relay.USER, sender, "m.id=? AND m.topic LIKE 'mac-chat-address-%'",
                                     (origin,), project)
            if not incoming:
                raise ValueError(tr("The originating request is unavailable to this agent."))
            thread = incoming[3] or str(origin)
            if db.execute("""SELECT 1 FROM messages WHERE id=?
                             AND json_extract(archive_metadata_json,'$.cue_intent') IS NOT NULL""", (origin,)).fetchone():
                intent = "peer"
            # A resumed agent may repeat an already delivered task with a new MCP session.
            key = json.dumps([origin, sender, subject, body], ensure_ascii=False).encode()
            ticket = hashlib.blake2b(key, digest_size=16).hexdigest()
        relay.prepare_project(db, project, [sender, recipient])
        request_id = mail_store.publish(db, project, sender, [recipient], body,
                                        subject=subject, thread=thread, topic=TOPIC + ticket,
                                        origin_request=origin, intent=intent)
    return {"ticket": ticket, "status": "pending", **wake(request_id)}


def rpc_error(code, message):
    return {"error": {"code": code, "message": message}}


def serve(sender, project, origin=None):
    session_key = secrets.token_bytes(32)

    def invoke(name, arguments, identifier):
        # The same RPC retried in this session maps to the same persisted request.
        ticket = hashlib.blake2b(json.dumps(identifier).encode(), key=session_key, digest_size=16).hexdigest()
        return call(name, arguments, project, sender, ticket, origin)

    serve_tools("cue-peer", tools_for(project, origin), invoke)


def serve_tools(server, definitions, invoke):
    initialized = False
    for line in sys.stdin.buffer:
        identifier = None
        try:
            request = json.loads(line)
        except (ValueError, UnicodeError):
            payload = rpc_error(-32700, "Parse error")
        else:
            if not isinstance(request, dict) or request.get("jsonrpc") != "2.0" or not isinstance(request.get("method"), str):
                payload = rpc_error(-32600, "Invalid request")
            elif "id" not in request:
                continue  # MCP notifications have no response.
            elif type(request["id"]) not in (str, int):
                payload = rpc_error(-32600, "Invalid request ID")
            else:
                identifier = request["id"]
                method = request["method"]
                params = request.get("params", {})
                if not isinstance(params, dict):
                    payload = rpc_error(-32602, "Invalid params")
                elif method == "initialize":
                    version = params.get("protocolVersion")
                    if not isinstance(version, str) or initialized:
                        payload = rpc_error(-32602, "Invalid initialization")
                    else:
                        initialized = True
                        payload = {"result": {"protocolVersion": version if version in PROTOCOLS else PROTOCOLS[0],
                                              "capabilities": {"tools": {}},
                                              "serverInfo": {"name": server, "version": "1.0"}}}
                elif method == "ping":
                    payload = {"result": {}}
                elif not initialized:
                    payload = rpc_error(-32002, "Initialize this server first")
                elif method == "tools/list":
                    payload = {"result": {"tools": definitions}}
                elif method == "tools/call" and any(tool["name"] == params.get("name") for tool in definitions):
                    try:
                        value = invoke(params["name"], params.get("arguments", {}), identifier)
                        result = {"content": [{"type": "text", "text": json.dumps(value, ensure_ascii=False)}]}
                    except (ValueError, RuntimeError, sqlite3.Error, OSError) as error:
                        result = {"isError": True, "content": [{"type": "text", "text": str(error)}]}
                    payload = {"result": result}
                elif method == "tools/call":
                    payload = rpc_error(-32602, "Unknown tool")
                else:
                    payload = rpc_error(-32601, "Method not found")
        print(json.dumps({"jsonrpc": "2.0", "id": identifier, **payload}), flush=True)


if __name__ == "__main__":
    os.umask(0o077)
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--agent", choices=AGENTS, required=True)
    parser.add_argument("--project", help="Restrict this server to an absolute project directory.")
    parser.add_argument("--request", type=int, help="Cue message originating this in-app exchange.")
    options = parser.parse_args()
    try:
        configured_project = project_for(None, options.project) if options.project is not None else None
    except ValueError as error:
        parser.error(str(error))
    try:
        serve(AGENTS[options.agent], configured_project, options.request)
    except BrokenPipeError:
        pass
