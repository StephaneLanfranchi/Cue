"""Run independent plan steps and keep each proposed file for local review."""
from contextlib import closing
import difflib
import fcntl
import hashlib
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

from agents.catalog import BY_NAME


def prepare(db):
    # Older queues allowed only one task per agent in a request.
    old = db.execute("SELECT sql FROM sqlite_master WHERE type='table' AND name='parallel_steps'").fetchone()
    migrate = old and "UNIQUE(project,thread,request,agent)" in old[0]
    if migrate:
        db.execute("ALTER TABLE parallel_steps RENAME TO previous_parallel_steps")
    db.execute("""CREATE TABLE IF NOT EXISTS parallel_steps(
        id INTEGER PRIMARY KEY, project TEXT NOT NULL, thread TEXT NOT NULL, request INTEGER NOT NULL,
        agent TEXT NOT NULL, title TEXT NOT NULL, instruction TEXT NOT NULL, model TEXT NOT NULL,
        status TEXT NOT NULL DEFAULT 'queued', summary TEXT, started REAL, ended REAL,
        UNIQUE(project,thread,request,agent,title))""")
    if migrate:
        db.execute("INSERT INTO parallel_steps SELECT * FROM previous_parallel_steps")
        db.execute("DROP TABLE previous_parallel_steps")
    if not any(row[1] == "resumes" for row in db.execute("PRAGMA table_info(parallel_steps)")):
        db.execute("ALTER TABLE parallel_steps ADD COLUMN resumes INTEGER NOT NULL DEFAULT 0")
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


def locked_titles(db, project, thread):
    if not db.execute("SELECT 1 FROM sqlite_master WHERE name='parallel_steps'").fetchone():
        return set()
    return {row[0] for row in db.execute("""SELECT title FROM parallel_steps WHERE project=? AND thread=?
        AND status IN ('queued','running','ready')""", (str(project), thread))}


def enqueue(db, project, thread, request, steps, tasks, models):
    # Caller holds BEGIN IMMEDIATE for assignment and file reservations.
    prepare(db)
    if not isinstance(tasks, list) or not 1 <= len(tasks) <= len(steps):
        raise ValueError(tr("Choose independent pending steps."))
    recorded = {title: (agent, instruction) for title, agent, instruction in db.execute(
        "SELECT title,agent,instruction FROM parallel_steps WHERE project=? AND thread=? AND request=?",
        (project, thread, request))}
    load = {name: 0 for name in models if name in BY_NAME}
    for agent, count in db.execute("""SELECT agent,count(*) FROM parallel_steps
            WHERE status IN ('queued','running') GROUP BY agent"""):
        if agent in load:
            load[agent] += count
    seen = set()
    for task in tasks:
        if not isinstance(task, dict) or set(task) != {"step", "instruction", "files"}:
            raise ValueError(tr("Invalid step."))
        number, instruction, files = task["step"], task["instruction"], task["files"]
        if (type(number) is not int or not 1 <= number <= len(steps) or number in seen
                or not isinstance(instruction, str) or not 0 < len(instruction.strip()) <= 4000):
            raise ValueError(tr("Invalid step or instruction."))
        if not isinstance(files, list) or len(files) > 16:
            raise ValueError(tr("Invalid step files."))
        seen.add(number)
        step = steps[number-1]
        owner = step.get("assignee")
        if owner in load and step["title"] not in recorded:
            load[owner] += 1
    locked = locked_titles(db, project, thread)
    reserved = {file_key(row[0]) for row in db.execute("""SELECT f.path FROM parallel_files f
        JOIN parallel_steps s ON s.id=f.job WHERE s.project=? AND (s.status IN ('queued','running')
        OR (s.status='ready' AND f.applied=0 AND f.candidate IS NOT NULL))""", (project,))}
    queued = []
    for task in tasks:
        number, instruction, files = task["step"], task["instruction"], task["files"]
        step = steps[number - 1]
        agent = step.get("assignee")
        if step["title"] in recorded:
            if recorded[step["title"]] != (agent, instruction):
                raise ValueError(tr("This step has already started."))
            continue
        if not agent and load:
            agent = min(load, key=load.get)
            load[agent] += 1
            step["assignee"] = agent
        if agent not in load or step["status"] != "todo":
            raise ValueError(tr("Choose an assigned, unfinished step for each agent."))
        if step["title"] in locked:
            raise ValueError(tr("This step has already started."))
        locked.add(step["title"])
        queued.append({"step": number, "agent": agent})
        job = db.execute("""INSERT INTO parallel_steps(project,thread,request,agent,title,instruction,model)
            VALUES(?,?,?,?,?,?,?)""", (project,thread,request,agent,step["title"],instruction,models.get(agent,""))).lastrowid
        for name in files:
            file = target(project, name)
            key = file_key(name)
            if key in reserved:
                raise ValueError(tr("Conflict on {0}. Split the changes or run these steps in sequence.").format(name))
            reserved.add(key)
            db.execute("INSERT INTO parallel_files(job,path,original) VALUES(?,?,?)", (job,name,contents(file)))
    return queued


def proposed_changes(data, originals):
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


def execute(root, db, job, ask, stopping=None):
    from discussions.live import LiveDiscussion
    import mailbox_relay as relay

    key, project, request, agent, title, instruction, model, thread = job
    originals = dict(db.execute("SELECT path,original FROM parallel_files WHERE job=?", (key,)))
    prompt = (tr("Perform only this independent step in read-only mode. Prepare the requested work. For a change, "
        "return the complete contents of each modified file from those provided. Cue will present the changes"
        " for approval. For analysis, return an empty files array. Disclose limitations and distinguish tests"
        " written from tests run. Respond only with JSON in the form {\"summary\":\"summary in the requested "
        "language\",\"files\":[{\"path\":\"path\",\"content\":\"complete contents\"}]}.\n")
              + json.dumps({"step": title, "instruction": instruction, "files": originals}, ensure_ascii=False))
    try:
        def read():
            path = root / "mailbox.sqlite3"
            if not path.exists():
                return []
            with closing(sqlite3.connect(path.as_uri() + "?mode=ro", uri=True)) as mailbox:
                return relay.shared_messages(mailbox, project, thread, request)

        # Check the draft in the same reservation. Never repeat a file write or restart the batch.
        draft = None
        missed = []
        for attempt in range(3):
            live = LiveDiscussion(read, thread=thread, worker=True, checking=attempt > 0)
            instruction_prompt = prompt
            if live.history:
                instruction_prompt += "\n" + tr("Latest shared discussion (context only):\n") + json.dumps(live.history, ensure_ascii=False)
            if draft is not None:
                instruction_prompt += "\n" + tr(
                    'Check the proposed result against the latest discussion in read-only mode. '
                    'Apply relevant user corrections to your assigned step only. Do not repeat completed actions. '
                    'If the draft is still correct, return only {"confirmed":true}. Otherwise return the corrected '
                    'complete JSON with summary and files.\n') + json.dumps(
                        {"draft": draft, "updates": missed}, ensure_ascii=False)
            answer = ask(root, agent, instruction_prompt, model, Path(project), request, False, None, None, live=live)
            data = json.loads(answer.strip().removeprefix("```json").removeprefix("```").removesuffix("```").strip())
            if draft is None or not (isinstance(data, dict) and len(data) == 1 and data.get("confirmed") is True):
                summary, changes = proposed_changes(data, originals)
                draft = data
            missed = live.unconfirmed_messages
            if not missed:
                break
        else:
            raise ValueError(tr("A discussion update was not confirmed. Review the step before retrying."))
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
        if stopping is not None and stopping.is_set():
            # The next application session takes over this read-only job under its exclusive lock.
            return
        with db:
            db.execute("UPDATE parallel_steps SET status='failed',summary=?,ended=? WHERE id=?",
                       (str(error)[:2000] or tr("Turn interrupted."),time.time(),key))
            update_progress(db, key, "todo")


def run_next(root, ask, stopping=None):
    database = root / "runtime.sqlite3"
    with closing(sqlite3.connect(database, timeout=10)) as db, db:
        db.execute("BEGIN IMMEDIATE")
        batch = db.execute("""SELECT project,thread,request FROM parallel_steps
            WHERE status='queued' ORDER BY id LIMIT 1""").fetchone()
        if not batch:
            return False
        jobs = db.execute("""SELECT id,project,request,agent,title,instruction,model,thread FROM parallel_steps
            WHERE id IN (SELECT MIN(id) FROM parallel_steps WHERE project=? AND thread=? AND request=?
                AND status='queued' GROUP BY agent) ORDER BY id""", batch).fetchall()
        for job in jobs:
            db.execute("UPDATE parallel_steps SET status='running',started=? WHERE id=?", (time.time(),job[0]))
            update_progress(db, job[0], "doing")

    def run(job):
        with closing(sqlite3.connect(database, timeout=10)) as worker:
            execute(root, worker, job, ask, stopping)

    workers = [threading.Thread(target=run, args=(job,), daemon=True) for job in jobs]
    for worker in workers:
        worker.start()
    for worker in workers:
        worker.join()
    return True


def recover_interrupted(db):
    # Keep the original reservation and execution order. Never replay a ready or applied proposal.
    db.execute("""UPDATE parallel_steps SET status='queued',resumes=1,started=NULL
                  WHERE status='running' AND resumes=0""")
    interrupted = db.execute("SELECT id FROM parallel_steps WHERE status='running'").fetchall()
    db.execute("""UPDATE parallel_steps SET status='failed',summary=?,
               ended=? WHERE status='running'""", (tr("Cue quit during this step."), time.time()))
    for (key,) in interrupted:
        update_progress(db, key, "todo")


def start_workers(root):
    import runtime_events
    # Called once while the application holds its unique session lock.
    with closing(sqlite3.connect(root / "runtime.sqlite3", timeout=10)) as db, db:
        db.execute("BEGIN IMMEDIATE")
        prepare(db)
        recover_interrupted(db)

    stopping = threading.Event()

    def ask(*args, live):
        return runtime_events.ask(*args, stop_event=stopping, live=live)

    def loop():
        while not stopping.is_set():
            try:
                if run_next(root, ask, stopping):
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


def try_writer(root, project):
    """Hold until the editing turn or approved write ends, including across Cue processes."""
    path = Path(project).resolve()
    try:
        info = path.stat()
        key = f"{info.st_dev}-{info.st_ino}"
    except FileNotFoundError:
        key = hashlib.sha256(os.fsencode(path)).hexdigest()
    lock = (root / f"writer-{key}.lock").open("a")
    try:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except BlockingIOError:
        lock.close()
        return None
    return lock


def apply(db, data):
    root = Path(db.execute("PRAGMA database_list").fetchone()[2]).parent
    writer = try_writer(root, data["project"])
    if writer is None:
        raise ValueError(tr("Another discussion is editing this project. Try again when it finishes."))
    with writer, db:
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
        try:
            apply_candidate(project, data["path"], original, candidate)
        except (ValueError, FileExistsError, FileNotFoundError) as error:
            # Release all remaining files from this proposal. Keep previously applied files intact.
            reason = tr("The file has changed since the run. Request a new proposal.")
            db.execute("UPDATE parallel_steps SET status='failed',summary=?,ended=? WHERE id=?",
                       (reason, time.time(), data["job"]))
            update_progress(db, data["job"], "todo")
            db.commit()  # The refusal must survive the error returned to the caller.
            raise ValueError(reason) from error
        db.execute("UPDATE parallel_files SET applied=1 WHERE job=? AND path=?", (data["job"],data["path"]))
        completed = db.execute("""UPDATE parallel_steps SET status='completed' WHERE id=? AND NOT EXISTS
            (SELECT 1 FROM parallel_files WHERE job=? AND candidate IS NOT NULL AND applied=0)""",
            (data["job"],data["job"]))
        if completed.rowcount:
            update_progress(db, data["job"], "done")


def apply_candidate(project, name, original, candidate):
    file = target(project, name)
    actual = contents(file)
    if actual == candidate:
        return
    if original != actual:
        raise ValueError(tr("The file has changed since the run. Request a new proposal."))
    with tempfile.NamedTemporaryFile(dir=file.parent, delete=False) as out:
        temp = Path(out.name)
    try:
        if original is not None:
            shutil.copy2(file, temp)
        temp.write_bytes(candidate.encode())
        if target(project, name) != file or contents(file) != original:
            raise ValueError(tr("The file changed during validation."))
        if original is None:
            os.link(temp, file)
        else:
            os.replace(temp, file)
    finally:
        temp.unlink(missing_ok=True)
