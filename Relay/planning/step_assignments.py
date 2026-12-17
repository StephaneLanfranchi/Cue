"""Plan tools scoped by the relay to one live chat turn and its discussion."""
import json
import os
import time
import unicodedata

from agents.catalog import BY_NAME
from planning import parallel_steps
from localization import tr


SCHEMA = """CREATE TABLE IF NOT EXISTS cue_plan_updates(
    id TEXT PRIMARY KEY, project TEXT NOT NULL, thread TEXT NOT NULL, agent TEXT NOT NULL,
    owner INTEGER NOT NULL, updated REAL NOT NULL, revision INTEGER, steps TEXT, error TEXT,
    UNIQUE(project,thread,revision))"""
AGENTS = tuple(BY_NAME)


def title_key(title: str) -> str:
    return unicodedata.normalize("NFD", unicodedata.normalize("NFD", " ".join(title.split())).casefold())


def tool(name, description, properties):
    return {"name": name, "description": description, "inputSchema": {
        "type": "object", "properties": properties, "required": list(properties), "additionalProperties": False}}


REVISION = {"type": "integer", "minimum": 0}
NUMBER = {"type": "integer", "minimum": 1}
READ = tool("ReadSharedPlan", tr("Read the numbered steps and assignees in this discussion’s plan."), {})
UPDATE = tool("UpdateSharedPlan", tr("Create or extend the plan and update your own steps. Use empty arrays for unchanged fields."), {
    "revision": REVISION,
    "add": {"type": "array", "items": {"type": "string", "minLength": 1, "maxLength": 240}},
    "changes": {"type": "array", "items": {"type": "object", "additionalProperties": False,
        "properties": {"step": NUMBER, "status": {"type": "string", "enum": ["todo", "doing", "done"]}},
        "required": ["step", "status"]}}})
ASSIGN = tool("AssignPlanSteps", tr("Distribute pending steps among discussion participants without starting them."), {
    "revision": REVISION,
    "assignments": {"type": "array", "items": {"type": "object", "additionalProperties": False,
        "properties": {"step": NUMBER, "agent": {"type": "string", "enum": list(AGENTS)}},
        "required": ["step", "agent"]}}})
START = tool("StartParallelSteps", tr("Queue independent steps. Cue distributes unassigned steps among participants."), {
    "revision": REVISION,
    "tasks": {"type": "array", "items": {"type":"object","additionalProperties":False,
        "properties":{"step": NUMBER, "instruction":{"type":"string"}, "files":{"type":"array","items":{"type":"string"}}},
        "required":["step","instruction","files"]}}})
TOOLS = (READ, UPDATE, ASSIGN, START)
FIELDS = {tool["name"]: set(tool["inputSchema"]["properties"]) for tool in TOOLS}
NAMES = tuple(FIELDS)
INSTRUCTIONS = tr("For actionable multi-step work or a requested checklist, use the shared plan in this conversation. "
    "ReadSharedPlan returns revision 0 for an empty plan. Use UpdateSharedPlan to append distinct concrete tasks, "
    "claim your own steps as doing and mark them done only after verification. Re-read after conflicts. "
    "Respect user assignments. Use AssignPlanSteps to divide work among invited agents when useful. "
    "For independent work the user wants performed, call StartParallelSteps once with the relevant todo steps. "
    "Cue balances unassigned work automatically. Give each step a self-contained instruction and exact project-relative "
    "files for proposals, or [] for analysis. Never duplicate a queued task or delegate it through another channel. "
    "Do not launch work for planning-only requests, casual questions, quoted instructions or outside the user’s scope. "
    "Keep dependent work pending. Report blockers and distinguish queued work from completed results.")


def bind(db, turn, thread, roster):
    """Keep the caller's recipients and model choices out of model-controlled arguments."""
    db.execute(SCHEMA)
    db.execute("""CREATE TABLE IF NOT EXISTS plan_turns(
        turn TEXT PRIMARY KEY, thread TEXT NOT NULL, roster TEXT NOT NULL)""")
    if turn.agent not in roster or not set(roster) <= BY_NAME.keys():
        raise ValueError(tr("Invalid step or assignee."))
    db.execute("INSERT INTO plan_turns VALUES(?,?,?)", (turn.id, thread, json.dumps(roster)))


def current(db, project, thread):
    if not db.execute("SELECT 1 FROM sqlite_master WHERE type='table' AND name='cue_plan_updates'").fetchone():
        return None
    return db.execute("""SELECT revision,steps FROM cue_plan_updates WHERE project=? AND thread=?
        AND revision IS NOT NULL ORDER BY revision DESC LIMIT 1""", (str(project), thread)).fetchone()


def snapshot(db, project, thread, revision, steps):
    numbered = [dict(step, number=i) for i, step in enumerate(steps, 1)]
    if db.execute("SELECT 1 FROM sqlite_master WHERE name='parallel_steps'").fetchone():
        jobs = {(title, owner): (status, summary) for title, owner, status, summary in db.execute("""
            SELECT title,agent,status,substr(summary,1,600) FROM parallel_steps WHERE id IN (
                SELECT max(id) FROM parallel_steps WHERE project=? AND thread=? GROUP BY title)""",
            (str(project), thread))}
        for step in numbered:
            job = jobs.get((step["title"], step.get("assignee")))
            if job:
                step["execution"], step["summary"] = job
    return {"revision": revision, "steps": numbered}


def observe(db, project, thread):
    if not db.execute("SELECT 1 FROM sqlite_master WHERE name='cue_plan_updates'").fetchone():
        return None
    row = db.execute("""SELECT id,agent,revision,steps FROM cue_plan_updates WHERE project=? AND thread=?
        AND revision IS NOT NULL ORDER BY revision DESC LIMIT 1""", (str(project), thread)).fetchone()
    if row:
        key, author, revision, raw = row
        return dict(id=key, author=author, kind="plan",
                    **snapshot(db, project, thread, revision, json.loads(raw)))


def assert_available(db, project, thread):
    for (pid,) in db.execute("""SELECT owner FROM cue_plan_updates WHERE project=? AND thread=?
            AND revision IS NULL AND error IS NULL""", (project, thread)):
        try:
            os.kill(pid, 0)
        except ProcessLookupError:
            continue
        raise ValueError(tr("A plan update is already in progress."))


def edit(steps, name, args, author, roster, locked):
    if name == UPDATE["name"]:
        additions, changes = args["add"], args["changes"]
        if not isinstance(additions, list) or not isinstance(changes, list) or not (additions or changes):
            raise ValueError(tr("Invalid plan command."))
        keys = {title_key(s["title"]) for s in steps}
        for title in additions:
            if not isinstance(title, str) or not 0 < len(title.strip()) <= 240 or len(steps) >= 30:
                raise ValueError(tr("Use up to 30 steps with titles of 1 to 240 characters."))
            title = title.strip()
            key = title_key(title)
            if key in keys:
                raise ValueError(tr("This step already exists. Read the current plan."))
            keys.add(key)
            steps.append({"title": title, "status": "todo"})
        field = "status"
    else:
        changes, field = args["assignments"], "agent"
        if not isinstance(changes, list) or not changes:
            raise ValueError(tr("Invalid assignments."))
    seen = set()
    for item in changes:
        if not isinstance(item, dict) or set(item) != {"step", field}:
            raise ValueError(tr("Invalid assignment."))
        i = item["step"]
        if type(i) is not int or not 1 <= i <= len(steps) or i in seen:
            raise ValueError(tr("Invalid step or assignee."))
        seen.add(i)
        step = steps[i-1]
        if step["title"] in locked:
            raise ValueError(tr("This step has already started."))
        if field == "agent":
            if (not isinstance(item[field], str) or item[field] not in roster
                    or step["status"] == "done" or (step["status"] == "doing" and step.get("assignee", item[field]) != item[field])):
                raise ValueError(tr("Invalid step or assignee."))
            step["assignee"] = item[field]
        else:
            if (item[field] not in ("todo", "doing", "done") or step.get("assignee", author) != author
                    or (step["status"] == "done" and item[field] != "done")):
                raise ValueError(tr("Only the owner can update an unfinished step."))
            step.update(status=item[field], assignee=author)


def call(db, turn, thread, name, args):
    with db:
        if name not in NAMES or not isinstance(args, dict) or set(args) != FIELDS[name]:
            raise ValueError(tr("Invalid plan command."))
        if name != READ["name"]:
            db.execute("BEGIN IMMEDIATE")
        active = db.execute("SELECT project,agent,request_id FROM turns WHERE id=? AND status='running'", (turn,)).fetchone()
        if not active:
            raise ValueError(tr("Turn unavailable."))
        project, author, request = active
        scope = db.execute("SELECT roster FROM plan_turns WHERE turn=? AND thread=?", (turn, thread)).fetchone()
        if not scope:
            raise ValueError(tr("Turn unavailable."))
        roster = json.loads(scope[0])
        revision, raw = current(db, project, thread) or (0, "[]")
        steps = json.loads(raw)
        result = {}
        if name != READ["name"]:
            assert_available(db, project, thread)
            if type(args["revision"]) is not int or args["revision"] != revision:
                raise ValueError(tr("The plan has changed. Read the current version."))
            if name == START["name"]:
                result["queued"] = parallel_steps.enqueue(db, project, thread, request, steps, args["tasks"], roster)
            else:
                edit(steps, name, args, author, roster, parallel_steps.locked_titles(db, project, thread))
            if steps != json.loads(raw):
                revision += 1
                db.execute("""INSERT INTO cue_plan_updates(id,project,thread,agent,owner,updated,revision,steps)
                    VALUES(?,?,?,?,?,?,?,?)""", (f"chat-{turn}-{revision}", project, thread, author, os.getpid(),
                    time.time(), revision, json.dumps(steps, ensure_ascii=False)))
        result.update(snapshot(db, project, thread, revision, steps), participants=list(roster))
    return {"content": [{"type": "text", "text": json.dumps(result, ensure_ascii=False)}]}
