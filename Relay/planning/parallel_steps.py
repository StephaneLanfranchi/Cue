"""Run independent plan steps and keep each proposed file for local review."""
from contextlib import closing
import difflib
import json
import os
from pathlib import Path
import shutil
import sqlite3
import tempfile
import threading
import time
from localization import tr
import unicodedata

AGENTS = ("Claude Code", "Codex")


def prepare(db):
    db.execute("""CREATE TABLE IF NOT EXISTS parallel_steps(
        id INTEGER PRIMARY KEY, project TEXT NOT NULL, thread TEXT NOT NULL, request INTEGER NOT NULL,
        agent TEXT NOT NULL, title TEXT NOT NULL, instruction TEXT NOT NULL, model TEXT NOT NULL,
        status TEXT NOT NULL DEFAULT 'queued', summary TEXT, started REAL, ended REAL,
        UNIQUE(project,thread,request,agent))""")
    db.execute("""CREATE TABLE IF NOT EXISTS parallel_files(job INTEGER NOT NULL, path TEXT NOT NULL,
        original TEXT, candidate TEXT, diff TEXT, applied INTEGER NOT NULL DEFAULT 0, PRIMARY KEY(job,path))""")


def target(project, name):
    if not isinstance(name, str) or not name or len(name) > 1024 or any(
            not part or part.startswith(".") for part in name.split("/")):
        raise ValueError(tr("Provide a project-relative file path."))
    root = Path(project).resolve(strict=True)
    file = root / name
    if file.resolve() != file or not file.parent.is_dir() or (file.exists() and
            (not file.is_file() or file.stat().st_nlink != 1 or file.stat().st_size > 250_000)):
        raise ValueError(tr("Text file unavailable for this step: {0}").format(name))
    return file


def file_key(name):
    return unicodedata.normalize("NFC", name).casefold()


def contents(file):
    return file.read_bytes().decode("utf-8") if file.exists() else None


def enqueue(db, project, thread, request, revision, steps, args, models):
    # Caller holds BEGIN IMMEDIATE for both reservations.
    prepare(db)
    if db.execute("SELECT 1 FROM parallel_steps WHERE project=? AND thread=? AND request=?",
                  (project, thread, request)).fetchone():
        return tr("This run has already been recorded.")
    if type(args.get("revision")) is not int or args["revision"] != revision:
        raise ValueError(tr("The plan has changed. Read the current version."))
    tasks = args.get("tasks")
    if not isinstance(tasks, list) or len(tasks) != 2:
        raise ValueError(tr("Choose two independent steps, one per agent."))
    agents = set()
    reserved = {file_key(row[0]) for row in db.execute("""SELECT f.path FROM parallel_files f
        JOIN parallel_steps s ON s.id=f.job WHERE s.project=? AND s.status IN ('queued','running')""", (project,))}
    for task in tasks:
        if not isinstance(task, dict) or set(task) != {"step","instruction","files"}:
            raise ValueError(tr("Invalid step."))
        number, instruction, files = task["step"], task["instruction"], task["files"]
        if type(number) is not int or not 1 <= number <= len(steps) or not isinstance(instruction, str) or not 0 < len(instruction.strip()) <= 4000:
            raise ValueError(tr("Invalid step or instruction."))
        step = steps[number - 1]
        agent = step.get("assignee")
        if agent not in AGENTS or agent in agents or step["status"] == "done":
            raise ValueError(tr("Choose an assigned, unfinished step for each agent."))
        if db.execute("""SELECT 1 FROM parallel_steps WHERE project=? AND thread=? AND title=?
                AND status IN ('queued','running')""", (project,thread,step["title"])).fetchone():
            raise ValueError(tr("This step has already started."))
        agents.add(agent)
        if not isinstance(files,list) or len(files) > 16:
            raise ValueError(tr("Invalid step files."))
        job = db.execute("""INSERT INTO parallel_steps(project,thread,request,agent,title,instruction,model)
            VALUES(?,?,?,?,?,?,?)""", (project,thread,request,agent,step["title"],instruction,models.get(agent,""))).lastrowid
        for name in files:
            file = target(project, name)
            key = file_key(name)
            if key in reserved:
                raise ValueError(tr("Conflict on {0}. Split the changes or run these steps in sequence.").format(name))
            reserved.add(key)
            db.execute("INSERT INTO parallel_files(job,path,original) VALUES(?,?,?)", (job,name,contents(file)))
    return tr("Both steps are queued. Their results will appear in the plan.")


def proposed_changes(answer, originals):
    data = json.loads(answer.strip().removeprefix("```json").removeprefix("```").removesuffix("```").strip())
    if not isinstance(data, dict) or not isinstance(data.get("summary"),str) or not data["summary"].strip():
        raise ValueError(tr("The agent did not return a summary."))
    if not isinstance(data.get("files"),list):
        raise ValueError(tr("Incomplete agent response."))
    results = {}
    for item in data["files"]:
        if not isinstance(item,dict) or not isinstance(item.get("path"),str):
            raise ValueError(tr("Invalid proposed file."))
        name, candidate = item["path"], item.get("content")
        if name not in originals or name in results or not isinstance(candidate,str) or len(candidate.encode()) > 300_000:
            raise ValueError(tr("The proposal exceeds the assigned scope."))
        if candidate == originals[name]:
            continue
        old = originals[name] or ""
        delta = difflib.unified_diff(old.splitlines(keepends=True), candidate.splitlines(keepends=True),
                fromfile="a/"+name if originals[name] is not None else "/dev/null", tofile="b/"+name)
        diff = "".join(line if line.endswith("\n") else line+"\n\\ No newline at end of file\n" for line in delta)
        results[name] = candidate, diff
    return data["summary"], results


def update_progress(db, key, status):
    from planning import step_assignments
    project, thread, agent, title = db.execute(
        "SELECT project,thread,agent,title FROM parallel_steps WHERE id=?", (key,)).fetchone()
    latest = step_assignments.current(db, project, thread)
    if not latest or db.execute("""SELECT 1 FROM parallel_steps WHERE project=? AND thread=? AND
            agent=? AND title=? AND id>?""", (project,thread,agent,title,key)).fetchone():
        return
    revision, raw = latest
    steps = json.loads(raw)
    matches = [s for s in steps if s["title"] == title and s.get("assignee") == agent]
    if len(matches) != 1 or matches[0]["status"] in (status, "done"):
        return
    matches[0]["status"] = status
    db.execute("""INSERT INTO cue_plan_updates(id,project,thread,agent,owner,updated,revision,steps)
        VALUES(?,?,?,?,?,?,?,?)""", (f"parallel-{key}-{revision+1}",project,thread,agent,os.getpid(),
        time.time(),revision+1,json.dumps(steps,ensure_ascii=False)))


def execute(root, db, job, ask):
    key, project, request, agent, title, instruction, model = job
    originals = dict(db.execute("SELECT path,original FROM parallel_files WHERE job=?", (key,)))
    prompt = (tr("Perform only this independent step in read-only mode. Prepare the requested work. For a change, "
        "return the complete contents of each modified file from those provided. Cue will present the changes"
        " for approval. For analysis, return an empty files array. Disclose limitations and distinguish tests"
        " written from tests run. Respond only with JSON in the form {\"summary\":\"summary in the requested "
        "language\",\"files\":[{\"path\":\"path\",\"content\":\"complete contents\"}]}.\n")
              + json.dumps({"step": title, "instruction": instruction, "files": originals}, ensure_ascii=False))
    try:
        answer = ask(root, agent, prompt, model, Path(project), request, False, None, None)
        summary, changes = proposed_changes(answer, originals)
        with db:
            for name, (candidate,diff) in changes.items():
                db.execute("UPDATE parallel_files SET candidate=?,diff=? WHERE job=? AND path=?", (candidate,diff,key,name))
            status = "ready" if changes else "completed"
            if originals and not changes:
                status = "unchanged"
            db.execute("UPDATE parallel_steps SET status=?,summary=?,ended=? WHERE id=?", (status,summary,time.time(),key))
            if not changes:
                update_progress(db, key, "todo" if originals else "done")
    except Exception as error:
        with db:
            db.execute("UPDATE parallel_steps SET status='failed',summary=?,ended=? WHERE id=?",
                       (str(error)[:2000] or tr("Turn interrupted."),time.time(),key))
            update_progress(db, key, "todo")


def run_next(root, ask):
    database = root / "runtime.sqlite3"
    with closing(sqlite3.connect(database, timeout=10)) as db, db:
        db.execute("BEGIN IMMEDIATE")
        batch = db.execute("""SELECT project,thread,request FROM parallel_steps
            WHERE status='queued' ORDER BY id LIMIT 1""").fetchone()
        if not batch:
            return False
        jobs = db.execute("""SELECT id,project,request,agent,title,instruction,model FROM parallel_steps
            WHERE project=? AND thread=? AND request=? AND status='queued' ORDER BY id""", batch).fetchall()
        for job in jobs:
            db.execute("UPDATE parallel_steps SET status='running',started=? WHERE id=?", (time.time(),job[0]))
            update_progress(db, job[0], "doing")

    def run(job):
        with closing(sqlite3.connect(database, timeout=10)) as worker:
            execute(root, worker, job, ask)

    workers = [threading.Thread(target=run, args=(job,), daemon=True) for job in jobs]
    for worker in workers:
        worker.start()
    for worker in workers:
        worker.join()
    return True


def start_workers(root):
    import runtime_events
    # Called once while the application holds its unique session lock.
    with closing(sqlite3.connect(root / "runtime.sqlite3", timeout=10)) as db, db:
        prepare(db)
        interrupted = db.execute("SELECT id FROM parallel_steps WHERE status='running'").fetchall()
        db.execute("""UPDATE parallel_steps SET status='failed',summary=?,
                   ended=? WHERE status='running'""", (tr("Cue quit during this step."), time.time()))
        for (key,) in interrupted:
            update_progress(db, key, "todo")

    stopping = threading.Event()

    def ask(*args):
        return runtime_events.ask(*args, stop_event=stopping)

    def loop():
        while not stopping.is_set():
            try:
                if run_next(root, ask):
                    continue
            except sqlite3.Error:
                pass
            stopping.wait(1)

    dispatcher = threading.Thread(target=loop, daemon=True)
    dispatcher.start()

    def stop():
        stopping.set()
        dispatcher.join(timeout=8)

    return stop


def apply(db, data):
    with db:
        db.execute("BEGIN IMMEDIATE")
        row = db.execute("""SELECT f.original,f.candidate,f.applied,s.project FROM parallel_files f
            JOIN parallel_steps s ON s.id=f.job WHERE s.id=? AND s.project=? AND s.thread=? AND f.path=?
            AND s.status IN ('ready','completed') AND f.candidate IS NOT NULL""",
            (data["job"],data["project"],data["thread"],data["path"])).fetchone()
        if not row:
            raise ValueError(tr("Proposal not found in this discussion."))
        original, candidate, applied, project = row
        if applied:
            return
        file = target(project,data["path"])
        actual = contents(file)
        if actual != candidate:
            if original != actual:
                raise ValueError(tr("The file has changed since the run. Request a new proposal."))
            with tempfile.NamedTemporaryFile(dir=file.parent,delete=False) as out:
                temp = Path(out.name)
            try:
                if original is not None:
                    shutil.copy2(file,temp)
                temp.write_bytes(candidate.encode())
                if target(project,data["path"]) != file or contents(file) != original:
                    raise ValueError(tr("The file changed during validation."))
                if original is None:
                    os.link(temp,file)
                else:
                    os.replace(temp,file)
            finally:
                temp.unlink(missing_ok=True)
        db.execute("UPDATE parallel_files SET applied=1 WHERE job=? AND path=?", (data["job"],data["path"]))
        completed = db.execute("""UPDATE parallel_steps SET status='completed' WHERE id=? AND NOT EXISTS
            (SELECT 1 FROM parallel_files WHERE job=? AND candidate IS NOT NULL AND applied=0)""",
            (data["job"],data["job"]))
        if completed.rowcount:
            update_progress(db, data["job"], "done")
