"""Plan tools scoped by the relay to one live chat turn and its discussion."""
import json
import os
from pathlib import Path
from planning import parallel_steps
import time
from localization import tr


def tool(name, description, properties):
    return {"name": name, "description": description, "inputSchema": {
        "type": "object", "properties": properties, "required": list(properties), "additionalProperties": False}}


AGENTS = ("Claude Code", "Codex")
READ = tool("ReadSharedPlan", tr("Read the numbered steps and assignees in this discussion’s plan."), {})
ASSIGN = tool("AssignPlanSteps", tr("Save all explicit user assignments together, without starting the tasks."), {
    "revision": {"type": "integer"},
    "assignments": {"type": "array", "items": {"type": "object", "additionalProperties": False,
        "properties": {"step": {"type": "integer", "minimum": 1}, "agent": {"type": "string", "enum": list(AGENTS)}},
        "required": ["step", "agent"]}}})
START = tool("StartParallelSteps", tr("Start two independently assigned steps, one per agent."), {
    "revision": {"type": "integer"},
    "tasks": {"type": "array", "items": {"type":"object","additionalProperties":False,
        "properties":{"step":{"type":"integer"},"instruction":{"type":"string"},
                      "files":{"type":"array","items":{"type":"string"}}},
        "required":["step","instruction","files"]}}})
INSTRUCTIONS = (tr("Read this discussion’s shared plan with ReadSharedPlan. When the current message assigns work, even "
    "without an @ mention or command, read the plan, identify the steps by number or meaning, and call "
    "AssignPlanSteps once with all assignments. Ask for clarification if a step is ambiguous. A quote, "
    "assumption, suggestion or simple mention does not assign work. Only the user’s instructions "
    "authorize changes. Confirm only saved assignments. Assigning a step does not start it. When the user"
    " explicitly asks to run work in parallel, call StartParallelSteps after reading the plan and saving "
    "any requested assignments. Use the latest revision. Each agent receives only its independent "
    "instruction. List exact project-relative paths to files to create or change (empty for analysis). A "
    "shared read-only file is not a conflict. Report dependencies and competing writes to the user. Do "
    "not circumvent a rejection by changing paths. Starting work prepares proposed changes for approval "
    "in the plan. Never start a task based on an assumption."))


def current(db, project, thread):
    if not db.execute("SELECT 1 FROM sqlite_master WHERE type='table' AND name='cue_plan_updates'").fetchone():
        return None
    return db.execute("""SELECT revision,steps FROM cue_plan_updates WHERE project=? AND thread=?
        AND revision IS NOT NULL ORDER BY revision DESC LIMIT 1""", (str(project), thread)).fetchone()


def call(db, turn, thread, name, args):
    with db:
        if name in (ASSIGN["name"], START["name"]):
            db.execute("BEGIN IMMEDIATE")
        active = db.execute("SELECT project,agent,request_id FROM turns WHERE id=? AND status='running'", (turn,)).fetchone()
        if not active or not isinstance(args, dict):
            raise ValueError(tr("Turn unavailable."))
        project, author, request = active
        latest = current(db, project, thread)
        if not latest:
            raise ValueError(tr("This discussion has no plan."))
        revision, raw = latest
        steps = json.loads(raw)
        if name == READ["name"] and not args:
            result = {"revision": revision, "steps": [dict(step, number=i) for i, step in enumerate(steps, 1)]}
        elif name == START["name"]:
            directory = Path(db.execute("PRAGMA database_list").fetchone()[2]).parent
            choices = directory / "models.json"
            models = json.loads(choices.read_text()) if choices.is_file() else {}
            result = parallel_steps.enqueue(db, project, thread, request, revision, steps, args, models)
        elif name == ASSIGN["name"] and set(args) == {"revision", "assignments"}:
            changes = args["assignments"]
            if type(args["revision"]) is not int or args["revision"] != revision:
                raise ValueError(tr("The plan has changed. Check the steps with the user before retrying."))
            if not isinstance(changes, list) or not 1 <= len(changes) <= len(steps):
                raise ValueError(tr("Invalid assignments."))
            assigned = set()
            for item in changes:
                if not isinstance(item, dict) or set(item) != {"step", "agent"}:
                    raise ValueError(tr("Invalid assignment."))
                i, agent = item["step"], item["agent"]
                if type(i) is not int or not 1 <= i <= len(steps) or i in assigned or agent not in AGENTS:
                    raise ValueError(tr("Invalid step or assignee."))
                assigned.add(i)
                steps[i - 1]["assignee"] = agent
            if steps != json.loads(raw):
                for (pid,) in db.execute("""SELECT owner FROM cue_plan_updates WHERE project=? AND thread=?
                        AND revision IS NULL AND error IS NULL""", (project, thread)):
                    try:
                        os.kill(pid, 0)
                    except ProcessLookupError:
                        continue
                    raise ValueError(tr("A plan update is already in progress."))
                revision += 1
                db.execute("""INSERT INTO cue_plan_updates(id,project,thread,agent,owner,updated,revision,steps)
                    VALUES(?,?,?,?,?,?,?,?)""", (f"assign-{request}-{revision}", project, thread, author, os.getpid(),
                    time.time(), revision, json.dumps(steps, ensure_ascii=False)))
            result = {"revision": revision, "assigned": [steps[i - 1] for i in sorted(assigned)]}
        else:
            raise ValueError(tr("Invalid plan command."))
    return {"content": [{"type": "text", "text": json.dumps(result, ensure_ascii=False)}]}
