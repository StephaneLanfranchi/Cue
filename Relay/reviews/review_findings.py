"""Turn-scoped ReportFindings tool for the two local CLI clients (MCP over stdio)."""
import json
from pathlib import Path, PurePosixPath
import re
import sqlite3
import subprocess
import sys


LEVELS = {"low": 5, "medium": 8, "high": 12, "xhigh": 20, "max": 32}
TEXT_FIELDS = {"file": 2048, "short_summary": 160, "summary": 4000,
               "failure_scenario": 4000, "category": 100}
VERDICTS = ["CONFIRMED", "PLAUSIBLE"]
OUTCOMES = ["fixed", "no_change_needed", "skipped"]
FIELDS = {key: {"type": "string", "minLength": 1, "maxLength": limit}
          for key, limit in TEXT_FIELDS.items()}
FIELDS.update(line={"type": "integer", "minimum": 1}, verdict={"type": "string", "enum": VERDICTS},
              outcome={"type": "string", "enum": OUTCOMES})
TOOL = {"name": "ReportFindings", "description": "Publish the ranked findings for this review in Cue. "
        "Sending the complete report again updates its outcomes.",
        "inputSchema": {"type": "object", "required": ["level", "findings"], "additionalProperties": False,
                        "properties": {"level": {"type": "string", "enum": list(LEVELS)},
                                       "findings": {"type": "array", "maxItems": 32, "items": {
                                           "type": "object", "additionalProperties": False,
                                           "properties": FIELDS, "required": sorted(FIELDS.keys() - {"outcome"})}}}}}


def output_schema():
    # Strict structured output requires every object property to be required.
    fields = {name: {"type": "string"} for name in TEXT_FIELDS}
    fields.update(line={"type": "integer"}, verdict={"type": "string", "enum": VERDICTS},
                  outcome={"type": ["string", "null"], "enum": [*OUTCOMES, None]})
    def record(properties):
        return {"type": "object", "properties": properties,
                "required": list(properties), "additionalProperties": False}
    report = record({"level": {"type": "string", "enum": list(LEVELS)},
                     "findings": {"type": "array", "items": record(fields)}})
    return record({"message": {"type": "string"}, "report": {"anyOf": [report, {"type": "null"}]}})


def publish(db, turn, report):
    if not isinstance(report, dict) or set(report) != {"level", "findings"}:
        raise ValueError("Expected level and findings.")
    level, rows = report["level"], report["findings"]
    if not isinstance(level, str) or level not in LEVELS or not isinstance(rows, list) or len(rows) > LEVELS[level]:
        raise ValueError("Invalid effort level or finding count.")
    for row in rows:
        if not isinstance(row, dict) or row.keys() - FIELDS.keys():
            raise ValueError("Invalid finding.")
        for name, limit in TEXT_FIELDS.items():
            value = row.get(name)
            if not isinstance(value, str) or not value.strip() or len(value) > limit:
                raise ValueError(f"Invalid {name}.")
        path = PurePosixPath(row["file"])
        if path.is_absolute() or ".." in path.parts or not path.name:
            raise ValueError("Expected a project-relative file.")
        if type(row.get("line")) is not int or not 1 <= row["line"] <= 2147483647:
            raise ValueError("Expected a positive line number.")
        if row.get("verdict") not in VERDICTS or ("outcome" in row and row["outcome"] not in OUTCOMES):
            raise ValueError("Invalid verdict or outcome.")
    with db:
        changed = db.execute("""UPDATE skill_runs SET report=? WHERE turn_id=? AND expects_report=1
            AND EXISTS (SELECT 1 FROM turns WHERE id=? AND status='running')""",
            (json.dumps(report, ensure_ascii=False), turn, turn)).rowcount
        if changed != 1:
            raise ValueError("This review is no longer active.")
    return {"content": [{"type": "text", "text": f"Cue recorded {len(rows)} findings."}]}


def native_text_report(answer, cwd, arguments):
    """Claude's compact review recipe emits one path:line — finding per item."""
    level = arguments.partition(" ")[0]
    if answer.strip() == "(none)":
        return {"level": level, "findings": []}
    pattern = re.compile(r"^(?:(?:[-*]|\d+[.)])\s+)?(?:\*\*)?`?(?P<file>[^\n`]+?\.[\w+-]+):"
                         r"(?P<line>[1-9]\d{0,8})(?:-\d+)?`?(?:\*\*)?\s*[:—–-]\s*(?P<summary>.+)$")
    findings = []
    for line in answer.splitlines():
        match = pattern.fullmatch(line.strip())
        if not match:
            continue
        path = Path(match["file"])
        if path.is_absolute():
            try:
                path = path.relative_to(cwd)
            except ValueError:
                continue
        if ".." in path.parts:
            continue
        summary = match["summary"].strip()
        title = re.split(r"(?<=[.!?])\s+", summary, maxsplit=1)[0]
        if len(title) > 100:
            title = title[:97].rsplit(" ", 1)[0] + "…"
        findings.append(dict(file=str(path), line=int(match["line"]), short_summary=title,
                             summary=summary, failure_scenario="", category="code-review", verdict="REPORTED"))
    return {"level": level, "findings": findings} if findings else None


def record_output(db, turn, response):
    report = response["report"]
    if report is not None:
        for row in report["findings"]:
            if row.get("outcome") is None:
                row.pop("outcome", None)
        publish(db, turn, report)
    return response["message"].strip()


DIFF_TOOL = {"name": "ReadReviewDiff", "description": "Read the local project diff for this review. "
             "Optionally compare HEAD with a local base branch.",
             "inputSchema": {"type": "object", "properties": {"base": {"type": "string"}},
                             "additionalProperties": False}}


def read_review_diff(db, turn, arguments):
    row = db.execute("SELECT project FROM turns WHERE id=? AND status='running'", (turn,)).fetchone()
    if not row or not isinstance(arguments, dict) or set(arguments) - {"base"}:
        raise ValueError("Invalid review request.")
    base = arguments.get("base", "@{upstream}")
    if not isinstance(base, str) or not base or base.startswith("-") or len(base) > 256:
        raise ValueError("Invalid base revision.")

    def git(*args):
        return subprocess.run(["/usr/bin/git", "--no-pager", *args], cwd=row[0], capture_output=True,
                              text=True, errors="replace", timeout=15)

    ref = git("rev-parse", "--verify", "--end-of-options", base + "^{commit}")
    flags = ["diff", "--no-ext-diff", "--no-textconv", "--relative", "--no-color"]
    parts = []
    if ref.returncode == 0:
        parts.append(git(*flags, ref.stdout.strip() + "...HEAD", "--", "."))
    elif "base" in arguments:
        raise ValueError("Local base revision unavailable.")
    parts.append(git(*flags, "HEAD", "--", "."))
    if any(part.returncode for part in parts):
        raise ValueError("Local Git diff unavailable. For a named file, use Read.")
    text = "\n".join(part.stdout for part in parts if part.stdout)
    if len(text) > 120000:
        raise ValueError("Diff too large. Request a narrower review target.")
    return {"content": [{"type": "text", "text": text or "No changes in the local diff."}]}


def serve(db, turn, local_diff=False, plan_thread=None):
    if plan_thread:
        from planning import step_assignments
    for line in sys.stdin.buffer:
        try:
            request = json.loads(line)
        except (ValueError, UnicodeError):
            continue
        if not isinstance(request, dict) or "id" not in request:
            continue
        response = {"jsonrpc": "2.0", "id": request["id"]}
        method = request.get("method")
        params = request.get("params", {})
        if method == "initialize":
            response["result"] = {"protocolVersion": "2025-06-18", "capabilities": {"tools": {}},
                                  "serverInfo": {"name": "cue", "version": "1.0"}}
        elif method == "ping":
            response["result"] = {}
        elif method == "tools/list":
            available = [TOOL, DIFF_TOOL] if local_diff else [TOOL]
            if plan_thread:
                available = [step_assignments.READ, step_assignments.ASSIGN, step_assignments.START]
            response["result"] = {"tools": available}
        elif method == "tools/call" and isinstance(params, dict):
            try:
                if plan_thread:
                    response["result"] = step_assignments.call(db, turn, plan_thread, params.get("name"), params.get("arguments", {}))
                elif params.get("name") == TOOL["name"]:
                    response["result"] = publish(db, turn, params.get("arguments"))
                elif local_diff and params.get("name") == DIFF_TOOL["name"]:
                    response["result"] = read_review_diff(db, turn, params.get("arguments", {}))
                else:
                    raise ValueError("Unknown tool.")
            except (ValueError, sqlite3.Error, OSError, subprocess.TimeoutExpired) as error:
                response["result"] = {"isError": True, "content": [{"type": "text", "text": str(error)}]}
        else:
            response["error"] = {"code": -32601, "message": "Method or tool unavailable"}
        print(json.dumps(response), flush=True)


if __name__ == "__main__":
    with sqlite3.connect(sys.argv[1], timeout=5) as database:
        if sys.argv[3:4] == ["--plan"] and len(sys.argv) == 5:
            sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
            serve(database, sys.argv[2], plan_thread=sys.argv[4])
        else:
            serve(database, sys.argv[2], sys.argv[3:] == ["--local-diff"])
