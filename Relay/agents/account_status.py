"""Read provider account limits and project sessions without starting a model turn."""

from contextlib import closing, contextmanager
from datetime import datetime
import json
import os
from pathlib import Path
import signal
import shutil
import re
import sqlite3
import subprocess
import sys
import time
from uuid import UUID

ROOT = Path.home() / "Library/Application Support/Cue/Relay"
sys.path.insert(0, str(Path(__file__).resolve().parents[1]))  # the app runs Python in isolated mode
from runtime_events import CLAUDE_READ_TOOLS, command_activity  # noqa: E402
from localization import tr
from agents.catalog import BY_NAME, MODEL_PREFIXES, accepts_model

# Control requests answer without a model turn. Hooks and MCP servers stay off so a
# reading neither runs the user's automations nor starts servers.
CLAUDE_QUIET = ["--strict-mcp-config", "--mcp-config", '{"mcpServers":{}}',
                "--settings", '{"disableAllHooks":true}']
LIMIT_TITLES = {"session": tr("5 hours"), "weekly_all": tr("7 days · all models")}


@contextmanager
def codex_rpc(*options):
    with subprocess.Popen(
        ["codex", "app-server", *options],
        stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True,
    ) as server:
        def send(message):
            server.stdin.write(json.dumps(message) + "\n")
            server.stdin.flush()

        def response(request_id):
            for line in server.stdout:
                message = json.loads(line)
                if message.get("id") == request_id:
                    if "result" not in message:
                        raise ValueError(tr("Codex denied the read request."))
                    return message["result"]
            raise EOFError

        try:
            send({"method": "initialize", "id": 1, "params": {
                "clientInfo": {"name": "cue", "title": "Cue", "version": "1"},
                "capabilities": {}}})
            response(1)
            send({"method": "initialized"})
            request_id = 1

            def request(method, params):
                nonlocal request_id
                request_id += 1
                send({"method": method, "id": request_id, "params": params})
                return response(request_id)

            yield request
        finally:
            server.terminate()
            try:
                server.wait(timeout=1)
            except subprocess.TimeoutExpired:
                server.kill()


def windows(result):
    buckets = result.get("rateLimitsByLimitId") or {}
    primary = result.get("rateLimits") or {}
    if primary:
        buckets.setdefault(primary.get("limitId") or "codex", primary)
    rows = []
    for key, bucket in sorted(buckets.items()):
        for slot in ("primary", "secondary"):
            window = bucket.get(slot)
            if window is None:
                continue
            rows.append({"id": f"{key}-{slot}", "bucket": bucket.get("limitName") or key,
                         "slot": slot, "minutes": window.get("windowDurationMins"),
                         "percent": window.get("usedPercent"), "reset": window.get("resetsAt")})
    return rows


def claude_control(request, cwd, *options):
    """Send one control request to a Claude Code process that never receives a prompt."""
    args = ["claude", "-p", "--input-format", "stream-json", "--output-format", "stream-json",
            "--verbose", "--no-session-persistence", *CLAUDE_QUIET, *options]
    with subprocess.Popen(args, cwd=cwd, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                          stderr=subprocess.DEVNULL, text=True) as process:
        try:
            requests = [{"subtype": "initialize"}]
            if request is not None:
                requests.append(request)
            for request_id, body in enumerate(requests, 1):
                process.stdin.write(json.dumps({"type": "control_request",
                                                "request_id": str(request_id), "request": body}) + "\n")
            process.stdin.flush()
            for line in process.stdout:
                try:
                    message = json.loads(line)
                except ValueError:
                    continue
                response = message.get("response") if message.get("type") == "control_response" else None
                if isinstance(response, dict) and response.get("request_id") == str(len(requests)):
                    if response.get("subtype") != "success" or not isinstance(response.get("response"), dict):
                        raise ValueError(tr("Claude Code denied the read request."))
                    return response["response"]
            raise EOFError
        finally:
            process.terminate()
            try:
                process.wait(timeout=1)
            except subprocess.TimeoutExpired:
                process.kill()


def timestamp(value):
    try:
        return datetime.fromisoformat(value).timestamp()
    except (TypeError, ValueError):
        return None


def number(value):
    return value if type(value) in (int, float) else None


def plan_limits(usage):
    result = {"plan": usage.get("subscription_type"), "available": usage.get("rate_limits_available") is True,
              "windows": [], "extra": None}
    limits = usage.get("rate_limits") or {}
    for row in limits.get("limits") or []:
        kind = row.get("kind")
        model = ((row.get("scope") or {}).get("model") or {}).get("display_name")
        # Rows are classified by kind; labels from the server are not stable.
        title = LIMIT_TITLES.get(kind) or (tr("7 days · {0}").format(model) if kind == "weekly_scoped" and model else kind)
        if isinstance(title, str):
            result["windows"].append({"id": f"{kind}-{model or ''}", "bucket": title,
                                      "percent": number(row.get("percent")),
                                      "reset": timestamp(row.get("resets_at"))})
    extra = limits.get("extra_usage")
    if isinstance(extra, dict) and type(extra.get("monthly_limit")) is int:
        places = extra.get("decimal_places")
        scale = 10 ** (places if type(places) is int else 2)
        result["extra"] = {"enabled": extra.get("is_enabled") is True,
                           "used": (number(extra.get("used_credits")) or 0) / scale,
                           "limit": extra["monthly_limit"] / scale, "currency": extra.get("currency") or "USD"}
    return result


def reply_session(project, request_ids, agent):
    """Look up the provider session through the addressed messages of this project."""
    marks = ",".join("?" for _ in request_ids)
    try:
        with closing(sqlite3.connect((ROOT / "runtime.sqlite3").as_uri() + "?mode=ro", uri=True)) as db:
            row = db.execute(f"""SELECT session_id FROM turns WHERE project=? AND agent=?
                AND receipt=0 AND status='completed' AND request_id IN ({marks})
                ORDER BY updated DESC LIMIT 1""", (str(project), agent, *request_ids)).fetchone()
    except sqlite3.OperationalError:
        # No journal yet, or one written before session identifiers were recorded.
        return None
    return str(UUID(row[0])) if row and row[0] else None


def codex_context(project, request_ids):
    session = reply_session(project, request_ids, "Codex")
    if not session:
        return None
    home = Path(os.environ.get("CODEX_HOME", Path.home() / ".codex"))
    # A rollout is private to this invocation. Never substitute a nearby session.
    paths = (home / "sessions").glob(f"*/*/*/rollout-*-{session}.jsonl")
    path = next(paths, None)
    if path is None:
        return None
    context = None
    with path.open("rb") as lines:
        for line in lines:
            if b'"token_count"' not in line:
                continue
            try:
                event = json.loads(line)
            except ValueError:
                continue
            payload = event.get("payload") or {}
            if event.get("type") != "event_msg" or payload.get("type") != "token_count":
                continue
            info = payload.get("info") or {}
            used = (info.get("last_token_usage") or {}).get("total_tokens")
            window = info.get("model_context_window")
            if type(used) is int and used >= 0 and type(window) is int and window > 0:
                context = {"used": used, "window": window}
    return context


def context_breakdown(usage):
    used, window = usage.get("totalTokens"), usage.get("maxTokens")
    if type(used) is not int or type(window) is not int or window <= 0:
        raise ValueError(tr("Incomplete context."))
    threshold = usage.get("autoCompactThreshold")
    categories = [{"id": item["id"], "name": item["name"], "tokens": item["tokens"]}
                  for item in usage.get("categories") or []
                  if item.get("kind") == "used" and isinstance(item.get("id"), str)
                  and isinstance(item.get("name"), str) and type(item.get("tokens")) is int]
    return {"used": used, "window": window, "model": usage.get("model"),
            "threshold": threshold if usage.get("isAutoCompactEnabled") and type(threshold) is int else None,
            "categories": sorted(categories, key=lambda item: -item["tokens"])}


def claude_context(project, request_ids):
    session = reply_session(project, request_ids, "Claude Code")
    if session is None:
        return None
    # Resume with the relay's tool set so the categories match what the turn loaded.
    usage = claude_control({"subtype": "get_context_usage", "detail": "summary"}, project,
                           "--resume", session, "--tools", CLAUDE_READ_TOOLS)
    return context_breakdown(usage)


def read_claude(reader, label):
    signal.alarm(20)
    try:
        return reader(), None
    except TimeoutError:
        return None, tr("Claude Code did not respond in time.")
    except FileNotFoundError:
        return None, tr("The claude command could not be found.")
    except (EOFError, OSError, ValueError, KeyError, TypeError, AttributeError):
        return None, tr("Claude Code did not report {0}.").format(label)
    finally:
        signal.alarm(0)


def claude_current_tasks(session):
    try:
        session_id = str(UUID(str(session)))
    except ValueError:
        return []
    home = Path(os.environ.get("CLAUDE_CONFIG_DIR", Path.home() / ".claude"))
    tasks = []
    for file in (home / "tasks" / session_id).glob("*.json"):
        try:
            task = json.loads(file.read_bytes())
        except (OSError, ValueError):
            continue
        if isinstance(task, dict) and task.get("status") == "in_progress" and isinstance(task.get("subject"), str):
            tasks.append({"id": file.stem, "kind": "todo", "status": "running", "title": task["subject"]})
    return tasks


def claude_sessions(project):
    output = subprocess.run(["claude", "agents", "--cwd", str(project), "--json", "--all"],
                            capture_output=True, check=True, timeout=8)
    sessions = []
    for item in json.loads(output.stdout):
        # Claude includes nested project directories in this filter.
        if Path(item["cwd"]).resolve() != project:
            continue
        background = item["kind"] == "background"
        key = item.get("id") or item.get("sessionId") or item.get("pid")
        if key is None:
            continue
        states = {"working": "running", "blocked": "blocked", "done": "completed",
                  "failed": "failed", "stopped": "cancelled", "busy": "running",
                  "waiting": "blocked", "idle": "idle"}
        state = item.get("state") or item.get("status")
        sessions.append({"id": f"claude-{key}", "agent": "Claude Code",
                         "title": item.get("name") or f"Session {str(key)[:8]}",
                         "status": states.get(state, state or "unknown"),
                         "kind": "background" if background else "interactive",
                         "tasks": claude_current_tasks(item.get("sessionId") or key)
                         if states.get(state) in ("running", "blocked") else [],
                         "time": item["startedAt"] / 1000})
    return sessions


CODEX_SOURCES = ["cli", "vscode", "exec", "appServer", "subAgent", "subAgentReview",
                 "subAgentThreadSpawn", "subAgentOther", "unknown"]


def codex_session(item, status, observed):
    source = item.get("source")
    subagent = (source.get("subAgent") or source.get("subagent")) if isinstance(source, dict) else None
    if item.get("threadSource") == "guardian_review" or subagent == {"other": "guardian"}:
        return None
    if item.get("parentThreadId") or subagent is not None:
        kind = "subagent"
    elif source == "exec" or item.get("threadSource") == "automation":
        kind = "background"
    else:
        kind = "interactive"
    preview = (item.get("preview") or "").strip().splitlines()
    title = item.get("name") or item.get("agentNickname") or (preview[0][:110] if preview else {"background": tr("Background"), "subagent": tr("Subagent"), "interactive": tr("Interactive session")}[kind])
    return {"id": "codex-" + item["id"], "agent": "Codex", "title": title,
            "kind": kind, "status": status, "time": observed}


def codex_live(project, request):
    sessions = {}
    cursor = None
    while True:
        loaded = request("thread/loaded/list", {"limit": 100, "cursor": cursor})
        if loaded["data"]:
            page = request("thread/list", {"cwd": str(project), "includedThreadIds": loaded["data"],
                           "sourceKinds": CODEX_SOURCES, "limit": 100, "useStateDbOnly": True})
            for item in page["data"]:
                status = item["status"]
                if item["cwd"] != str(project) or status["type"] == "notLoaded":
                    continue
                state = {"active": "running", "systemError": "failed", "idle": "idle"}.get(status["type"], "unknown")
                if status.get("activeFlags"):
                    state = "blocked"
                session = codex_session(item, state, item["updatedAt"])
                if session:
                    sessions[item["id"]] = session
        cursor = loaded.get("nextCursor")
        if not cursor:
            return sessions


def codex_database(home, name):
    files = [(int(version), path) for path in home.glob(f"{name}_*.sqlite")
             if (version := path.stem.removeprefix(name + "_")).isdigit()]
    if not files:
        raise FileNotFoundError(name)
    return max(files)[1].resolve().as_uri() + "?mode=ro"


def codex_recorded(project, home, sessions, relay_ids):
    # Separate app-server processes can report an external running turn as
    # interrupted. Use the status Codex actually persisted for the latest turn.
    today = datetime.now().replace(hour=0, minute=0, second=0, microsecond=0).timestamp()
    with closing(sqlite3.connect(codex_database(home, "state"), uri=True, timeout=1)) as db:
        db.row_factory = sqlite3.Row
        db.execute("ATTACH DATABASE ? AS history", (codex_database(home, "thread_history"),))
        db.execute("PRAGMA query_only=ON")
        for item in db.execute("""
            SELECT t.id, t.source, t.thread_source AS threadSource, t.name,
                   t.agent_nickname AS agentNickname, substr(t.title,1,110) AS preview,
                   t.updated_at AS updated, h.status, h.completed_at, h.started_at
            FROM threads t LEFT JOIN history.thread_turns h ON h.thread_id=t.id AND h.rollout_ordinal=(
                SELECT last.rollout_ordinal FROM history.thread_turns last WHERE last.thread_id=t.id
                ORDER BY last.rollout_ordinal DESC LIMIT 1)
            WHERE t.cwd=? AND t.archived=0""", (str(project),)):
            key = item["id"]
            if key in sessions or key in relay_ids:
                continue
            observed = item["completed_at"] or max(item["updated"], item["started_at"] or 0)
            status = item["status"]
            if observed < today and status != "inProgress":
                continue
            descriptor = dict(item)
            if descriptor["source"].startswith("{"):
                descriptor["source"] = json.loads(descriptor["source"])
            state = {"completed": "completed", "interrupted": "interrupted", "failed": "failed",
                     "inProgress": "recordedRunning" if observed >= today else "unknown"}.get(status, "unknown")
            row = codex_session(descriptor, state, observed)
            if row:
                sessions[key] = row

        # Active tool operations belong to a particular turn; older turns can
        # retain unfinished items even after their session has moved on.
        if not db.execute("SELECT 1 FROM history.sqlite_master WHERE type='table' AND name='thread_items'").fetchone():
            return
        for key, row in sessions.items():
            if row["status"] not in ("running", "recordedRunning", "blocked"):
                continue
            items = db.execute("""
                SELECT item_id, item_type, json_extract(item_json,'$.commandActions'),
                       json_extract(item_json,'$.command'), json_extract(item_json,'$.tool')
                FROM history.thread_items WHERE thread_id=?1 AND turn_id=(
                    SELECT turn_id FROM history.thread_turns WHERE thread_id=?1 ORDER BY rollout_ordinal DESC LIMIT 1)
                AND item_type IN ('commandExecution','mcpToolCall','fileChange','webSearch')
                AND json_extract(item_json,'$.status') IN ('inProgress','in_progress','running')
                ORDER BY rollout_ordinal""", (key,))
            tasks = []
            for identifier, kind, actions, command, tool in items:
                if kind == "commandExecution":
                    title = command_activity(command, json.loads(actions or "[]"))
                else:
                    title = {"mcpToolCall": tool or tr("Tool call"), "fileChange": tr("File edit"),
                             "webSearch": tr("Web search")}[kind]
                tasks.append({"id": identifier, "kind": "tool", "status": "running", "title": title})
            row["tasks"] = tasks


def codex_relay_ids(project):
    journal = ROOT / "runtime.sqlite3"
    if not journal.exists():
        return set()
    with closing(sqlite3.connect(journal.as_uri() + "?mode=ro", uri=True)) as db:
        if "session_id" not in {col[1] for col in db.execute("PRAGMA table_info(turns)")}:
            return set()
        return {row[0] for row in db.execute("""SELECT session_id FROM turns WHERE project=?
                AND agent='Codex' AND session_id IS NOT NULL""", (str(project),))}


def project_sessions(project):
    sessions, issues = [], []
    try:
        sessions.extend(claude_sessions(project))
    except (OSError, ValueError, KeyError, TypeError, subprocess.SubprocessError):
        issues.append(tr("Claude Code sessions unavailable."))
    codex = {}
    home = Path(os.environ.get("CODEX_HOME", Path.home() / ".codex"))
    if (home / "app-server-control/app-server-control.sock").is_socket():
        signal.alarm(3)
        try:
            with codex_rpc("proxy") as request:
                codex = codex_live(project, request)
        except (EOFError, OSError, ValueError, KeyError, TypeError):
            pass  # The local catalogue also works when a shared server is absent or restarting.
        finally:
            signal.alarm(0)
    signal.alarm(15)
    try:
        relay_ids = codex_relay_ids(project)
        for key in relay_ids:
            codex.pop(key, None)
        codex_recorded(project, home, codex, relay_ids)
    except (EOFError, OSError, ValueError, KeyError, TypeError, sqlite3.Error):
        issues.append(tr("Could not read the full local Codex catalog."))
    finally:
        signal.alarm(0)
    sessions.extend(sorted(codex.values(), key=lambda row: (
        row["status"] not in ("running", "recordedRunning", "blocked"), -row["time"])))
    return {"sessions": sessions, "issues": issues}


def timeout(*_):
    raise TimeoutError


def agent_models(agent):
    command = BY_NAME[agent].command
    if not shutil.which(command):
        return {"installed": False, "models": []}
    models = {}
    try:
        if agent == "Claude Code":
            for item in claude_control(None, ROOT).get("models", []):
                key = item.get("value")
                if key and key != "default":
                    models[key] = item.get("displayName") or key
        elif agent == "Gemini":
            # The npm CLI ships its model IDs locally; non-npm distributions can use auto.
            package = Path(shutil.which(command)).resolve().parent.parent
            model_file = package / "node_modules/@google/gemini-cli-core/dist/src/config/models.js"
            if model_file.is_file():
                for key in re.findall(r"^export const (?:DEFAULT|PREVIEW)_GEMINI_(?:FLASH_(?:LITE_)?)?MODEL = ['\"](gemini-[a-zA-Z0-9._-]+)['\"]", model_file.read_text(), re.M):
                    models[key] = key
            if configured := os.environ.get("GEMINI_MODEL"):
                models[configured] = configured
        elif command == "opencode":
            result = subprocess.run([command, "models", "--standalone"], stdin=subprocess.DEVNULL,
                                    capture_output=True, text=True, timeout=9, check=True)
            for line in result.stdout.splitlines():
                key = line.strip()
                if re.fullmatch(r"[\w.-]+/[\w./:-]+", key):
                    models[key] = key
        elif agent == "Cursor Agent":
            result = subprocess.run([command, "--list-models"], stdin=subprocess.DEVNULL,
                                    capture_output=True, text=True, timeout=9, check=True)
            plain = re.sub(r"\x1b\[[0-9;]*m", "", result.stdout)
            for line in plain.splitlines():
                match = re.fullmatch(r"\s*([a-z0-9][a-z0-9.:-]*)\s+(?:-|–|—)\s+(.+?)\s*", line)
                if match:
                    models[match[1]] = match[2]
            if not models:
                return {"installed": True, "models": [], "issue": tr("Cursor does not report any models for this account.")}
        elif agent == "Codex":
            with codex_rpc("--listen", "stdio://") as request:
                cursor = None
                while True:
                    page = request("model/list", {"limit": 100, "cursor": cursor})
                    for item in page["data"]:
                        key = item.get("model") or item.get("id")
                        if key and not item.get("hidden"):
                            models[key] = item.get("displayName") or key
                    cursor = page.get("nextCursor")
                    if not cursor:
                        break
    except (EOFError, OSError, ValueError, KeyError, TypeError, subprocess.SubprocessError):
        return {"installed": True, "models": [], "issue": tr("{0} catalog unavailable.").format(agent)}
    return {"installed": True, "models": [{"id": key, "title": title} for key, title in models.items()]}


def agent_catalogs(command):
    # One discovery per executable, even when it serves several recipients.
    agents = [agent.name for agent in BY_NAME.values() if agent.command == command]
    primary = next(name for name in agents if name not in MODEL_PREFIXES)
    catalog = agent_models(primary)
    result = {primary: catalog}
    for agent in agents:
        if agent in MODEL_PREFIXES:
            models = [item for item in catalog["models"] if accepts_model(agent, item["id"])]
            result[agent] = {"installed": bool(models), "models": models}
            if not models and catalog["installed"]:
                result[agent]["issue"] = catalog.get("issue") or tr("Connect a matching model in OpenCode.")
    return result


def main():
    signal.signal(signal.SIGALRM, timeout)
    if len(sys.argv) == 3 and sys.argv[1] == "--agent-catalogs":
        signal.alarm(12)
        try:
            print(json.dumps(agent_catalogs(sys.argv[2])))
        finally:
            signal.alarm(0)
        return
    if len(sys.argv) == 4 and sys.argv[1] == "--default-model":
        agent, project = sys.argv[2], Path(sys.argv[3])
        model = None
        signal.alarm(12)
        try:
            if agent == "Claude Code":
                result = claude_control({"subtype": "get_context_usage", "detail": "summary"}, project)
                model = result.get("model")
            elif agent == "Codex":
                # The relay runs codex exec with --ignore-user-config.
                with codex_rpc("--listen", "stdio://") as request:
                    cursor = None
                    while True:
                        page = request("model/list", {"limit": 100, "cursor": cursor})
                        model = next((item["model"] for item in page["data"] if item.get("isDefault")), None)
                        cursor = page.get("nextCursor")
                        if model or not cursor:
                            break
        except (EOFError, OSError, ValueError, KeyError, TypeError, subprocess.SubprocessError):
            pass
        finally:
            signal.alarm(0)
        print(json.dumps({"model": model}))
        return
    if len(sys.argv) == 3 and sys.argv[1] == "--sessions":
        print(json.dumps(project_sessions(Path(sys.argv[2]).resolve())))
        return
    if len(sys.argv) == 2 and sys.argv[1] == "--claude-usage":
        usage, error = read_claude(lambda: plan_limits(claude_control(
            {"subtype": "get_usage", "skip_behaviors": True}, ROOT)), tr("account limits"))
        result = usage or plan_limits({})
        print(json.dumps(result | {"error": error, "checked": time.time()}))
        return
    if len(sys.argv) == 4 and sys.argv[1] == "--codex-context":
        project = Path(sys.argv[2]).resolve(strict=True)
        ids = [int(item) for item in sys.argv[3].split(",") if item]
        print(json.dumps({"context": codex_context(project, ids) if ids else None}))
        return
    if len(sys.argv) == 4 and sys.argv[1] == "--claude-context":
        project = Path(sys.argv[2]).resolve(strict=True)
        request_ids = [int(item) for item in sys.argv[3].split(",") if item]
        context, error = read_claude(lambda: claude_context(project, request_ids) if request_ids else None,
                                     tr("session context"))
        print(json.dumps({"context": context, "error": error, "checked": time.time()}))
        return
    signal.alarm(18)
    result = {"windows": []}
    try:
        with codex_rpc("--listen", "stdio://") as request:
            result["windows"] = windows(request("account/rateLimits/read", {"excludeResetCreditDetails": True}))
    except TimeoutError:
        result["error"] = tr("Codex did not respond in time.")
    except FileNotFoundError:
        result["error"] = tr("The codex command could not be found.")
    except (EOFError, OSError, ValueError, TypeError, AttributeError):
        result["error"] = tr("The Codex server did not report the account limits.")
    finally:
        signal.alarm(0)
    result["checked"] = time.time()
    print(json.dumps(result))


if __name__ == "__main__":
    main()
