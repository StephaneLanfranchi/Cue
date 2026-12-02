"""Prepare, test, review and explicitly apply one Swift finding from Parcours."""
from contextlib import closing
import difflib
import fcntl
import hashlib
import json
import os
from pathlib import Path
import resource
import shutil
import signal
import sqlite3
import subprocess
import sys
import tempfile
from uuid import UUID

sys.path.insert(0, str(Path(__file__).resolve().parent / "Relay"))
from localization import tr

RELAY = Path.home() / "Library/Application Support/Cue/Relay"
JOBS = Path.home() / "Library/Application Support/Cue/Corrections"
AGENTS = {"Codex": "Claude Code", "Claude Code": "Codex"}


def save(folder, state):
    with tempfile.NamedTemporaryFile(mode="w", dir=folder, delete=False) as out:
        json.dump(state, out, ensure_ascii=False)
        out.flush()
        os.fsync(out.fileno())
    os.replace(out.name, folder / "state.json")


def finding_for(run, index):
    with closing(sqlite3.connect((RELAY / "runtime.sqlite3").as_uri() + "?mode=ro", uri=True)) as db:
        row = db.execute("""SELECT t.project,t.agent,t.request_id,s.report FROM turns t
            JOIN skill_runs s ON s.turn_id=t.id WHERE t.id=? AND t.status='completed'
            AND s.skill IN ('code-quality','code-review')""", (run,)).fetchone()
    if not row:
        raise ValueError(tr("The completed report could not be found."))
    project, agent, request, report = row
    item = json.loads(report)["findings"][index]
    root = Path(project).resolve(strict=True)
    file = root / item["file"]
    if (file.resolve(strict=True) != file or not file.is_relative_to(root) or file.suffix != ".swift"
            or not file.is_file() or file.stat().st_size > 250_000):
        raise ValueError(tr("Choose a Swift file in the project under 250 KB, without symbolic links."))
    return root, file, agent, request, item


def agent_json(agent, prompt, root, request, models):
    sys.path.insert(0, str(Path(__file__).resolve().parent / "Relay"))
    from runtime_events import ask
    answer = ask(RELAY, agent, prompt + tr("\nRespond only with valid JSON."), models.get(agent, ""),
                 root, request, False, None, None)
    if answer.startswith("```") and answer.rstrip().endswith("```"):
        answer = answer.split("\n", 1)[-1].rstrip()[:-3]
    return json.loads(answer)


def propose(source, data):
    text = source
    edits, checks = data["edits"], data["tests"]
    if not isinstance(edits, list) or not 1 <= len(edits) <= 16:
        raise ValueError(tr("No usable targeted edit."))
    for edit in edits:
        old, new = edit["old"], edit["new"]
        if not old or text.count(old) != 1 or old == new:
            raise ValueError(tr("The proposed edit does not match exactly one passage in the file."))
        text = text.replace(old, new, 1)
    if text == source or len(text.encode()) > 300_000:
        raise ValueError(tr("The proposed change is empty or too large."))
    if not isinstance(checks, list) or not 1 <= len(checks) <= 8:
        raise ValueError(tr("The proposal must include one to eight focused tests."))
    for test in checks:
        if not all(isinstance(test[k], str) and 0 < len(test[k].strip()) <= limit
                   for k, limit in [("name", 160), ("expression", 4000)]):
            raise ValueError(tr("Incomplete test case."))
    return text, checks


# Compile and run agent-proposed Swift only in a local scratch directory.
# The runtime profile cannot spawn tools, access the project, write files or use the network.
def run_isolated(args, scratch, developer, compile=False):
    profile = """
(version 1)
(deny default)
(import "system.sb")
(allow sysctl-read file-read-metadata)
(allow file-read* file-map-executable (subpath "/usr") (subpath (param "DEV")) (subpath (param "TMP")))
(allow file-read* (literal "/dev/null") (literal "/dev/urandom") (literal "/dev/random"))
(allow process-exec (literal (param "EXE")))
"""
    if compile:
        profile += """
(allow process-fork)
(allow process-exec (subpath (param "DEV")) (subpath "/usr/bin"))
(allow file-write* (subpath (param "TMP")) (literal "/dev/null"))
"""
    def limits():
        resource.setrlimit(resource.RLIMIT_CORE, (0, 0))
        resource.setrlimit(resource.RLIMIT_CPU, (45, 50) if compile else (5, 6))
        resource.setrlimit(resource.RLIMIT_FSIZE, (64 << 20, 64 << 20) if compile else (1 << 20, 1 << 20))

    command = ["/usr/bin/sandbox-exec", "-D", f"TMP={scratch}", "-D", f"DEV={developer}",
               "-D", f"EXE={args[0]}", "-p", profile, *map(str, args)]
    env = {"HOME": str(scratch), "TMPDIR": str(scratch), "PATH": "/usr/bin:/bin",
           "SWIFT_BACKTRACE": "enable=no", "LC_ALL": "C"}
    with tempfile.TemporaryFile(dir=scratch) as out:
        with subprocess.Popen(command, cwd=scratch, env=env, stdin=subprocess.DEVNULL,
                              stdout=out, stderr=subprocess.STDOUT, preexec_fn=limits, start_new_session=True) as proc:
            try:
                code = proc.wait(timeout=90 if compile else 8)
            except subprocess.TimeoutExpired:
                os.killpg(proc.pid, signal.SIGKILL)
                raise ValueError(tr("Swift verification timed out."))
        out.seek(0)
        return code, out.read(3000).decode(errors="replace").strip()


def test_versions(source, candidate, checks, state, folder):
    compiler = Path(subprocess.check_output(["/usr/bin/xcrun", "--find", "swiftc"], text=True).strip())
    developer = Path(subprocess.check_output(["/usr/bin/xcode-select", "-p"], text=True).strip()).resolve()
    if developer.parent.name == "Contents":
        developer = developer.parent
    sdk = subprocess.check_output(["/usr/bin/xcrun", "--sdk", "macosx", "--show-sdk-path"], text=True).strip()
    cases = [f"case \"{i}\": passed = ({t['expression']})" for i, t in enumerate(checks)]
    harness = "import Foundation\nlet passed: Bool\nswitch CommandLine.arguments[1] {\n" + "\n".join(cases)
    harness += "\ndefault: exit(2)\n}\nexit(passed ? 0 : 1)\n"
    with tempfile.TemporaryDirectory(prefix="cue-swift-") as temp:
        scratch = Path(temp).resolve()
        (scratch / "main.swift").write_text(harness)
        for key, text in [("before", source), ("after", candidate)]:
            (scratch / "Subject.swift").write_text(text)
            code, log = run_isolated([compiler, "-sdk", sdk, "-module-cache-path", str(scratch / "Modules"),
                                      "Subject.swift", "main.swift", "-o", "check"], scratch, developer, compile=True)
            if code:
                raise ValueError(tr("Focused build failed ") + (tr("before") if key == "before" else tr("after"))
                                 + tr(" the fix.\n") + log.replace(str(scratch), ".")[:2200])
            for i, test in enumerate(checks):
                code, log = run_isolated([scratch / "check", str(i)], scratch, developer)
                test[key] = code
                if log:
                    test[key + "Output"] = log.replace(str(scratch), ".")[:800]
                save(folder, state)
    return all(t["after"] == 0 for t in checks) and any(t["before"] != 0 for t in checks)


def digest(data):
    return hashlib.sha256(data).hexdigest()


def prepare(folder, state, run, index, feedback):
    root, file, author, request, item = finding_for(run, index)
    reviewer = AGENTS[author]
    raw = file.read_bytes()
    source = raw.decode("utf-8")
    relative = str(file.relative_to(root))
    state.update(status="preparing", author=author, reviewer=reviewer, file=relative, base=digest(raw))
    save(folder, state)
    models_file = RELAY / "models.json"
    models = json.loads(models_file.read_text()) if models_file.exists() else {}
    brief = (tr("Fix only this Swift finding ({0}, {1}), without writing to disk. The user will review the "
        "correction. Preserve the API and other behavior. Propose exact replacements and test cases. Each "
        "Swift Bool expression must call the actual code, be self-contained, deterministic and compilable "
        "with the file alone and import Foundation. Include a regression test and a nominal case. Do not "
        "access the system or network. Format {{\"edits\":[{{\"old\":\"exact "
        "text\",\"new\":\"replacement\"}}],\"tests\":[{{\"name\":\"test name\",\"expression\":\"Swift Bool "
        "expression\"}}]}}.").format(run, index))
    if feedback:
        brief += tr("\nPrevious attempt: ") + feedback
    evidence = tr("\nFinding in {0}: {1}\nCurrent file:\n{2}").format(relative, json.dumps(item, ensure_ascii=False), source)
    candidate, checks = propose(source, agent_json(author, brief + evidence, root, request, models))
    patch = "".join(difflib.unified_diff(source.splitlines(True), candidate.splitlines(True),
                                         fromfile="a/" + relative, tofile="b/" + relative))
    state.update(status="testing", diff=patch, candidate=candidate, tests=checks, candidateHash=digest(candidate.encode()))
    save(folder, state)
    try:
        passed = test_versions(source, candidate, checks, state, folder)
    except (ValueError, subprocess.SubprocessError, OSError) as error:
        passed = False
        state["error"] = str(error)[:2500]
    state["status"] = "reviewing"
    save(folder, state)
    review = agent_json(reviewer, tr("Independently review the following correction in read-only mode. Verify the finding, regressions and"
        " relevance of the tests actually executed (before/after are exit codes, 0 means success). Reject if "
        "the problem remains or tests are misleading. Explain in two or three sentences in the user’s "
        "language. Format {\"approved\":true or false,\"comment\":\"reasoned opinion\"}.")
                        + evidence + tr("\nProposed diff:\n") + patch + tr("\nTests run:\n") +
                        json.dumps(checks, ensure_ascii=False) + "\n" + state.get("error", ""), root, request, models)
    if type(review.get("approved")) is not bool or not isinstance(review.get("comment"), str) or not review["comment"].strip():
        raise ValueError(tr("Incomplete reviewer feedback."))
    state.update(review=review["comment"], approved=review["approved"],
                 status="ready" if passed and review["approved"] else "blocked")
    if not passed and not state.get("error"):
        state["error"] = tr("A test must reproduce the defect and all tests must pass after the correction.")
    save(folder, state)


def apply(folder, state, run, index):
    if state.get("status") not in {"ready", "applying"}:
        raise ValueError(tr("This correction is not ready to approve."))
    root, file, *_ = finding_for(run, index)
    if str(file.relative_to(root)) != state["file"]:
        raise ValueError(tr("The file containing the finding has changed."))
    candidate = state["candidate"].encode()
    if digest(candidate) != state["candidateHash"]:
        raise ValueError(tr("The saved proposal has changed."))
    current = digest(file.read_bytes())
    if not (state["status"] == "applying" and current == state["candidateHash"]):
        if current != state["base"]:
            raise ValueError(tr("The file has changed since review. Prepare a new correction."))
        state.update(status="applying", pid=os.getpid())
        save(folder, state)
        with tempfile.NamedTemporaryFile(dir=file.parent, delete=False) as out:
            temp = Path(out.name)
        try:
            shutil.copy2(file, temp)
            temp.write_bytes(candidate)
            if digest(file.read_bytes()) != state["base"]:
                raise ValueError(tr("The file was modified during validation."))
            os.replace(temp, file)
        finally:
            temp.unlink(missing_ok=True)
    state["status"] = "applied"
    save(folder, state)


def main(action, run, index):
    os.umask(0o077)
    run = str(UUID(run))
    index = int(index)
    if not 0 <= index < 32 or action not in {"prepare", "apply"}:
        raise ValueError(tr("Unknown action or finding."))
    folder = JOBS / f"{run}-{index}"
    folder.mkdir(mode=0o700, parents=True, exist_ok=True)
    with (folder / "lock").open("a") as lock:
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            return
        path = folder / "state.json"
        state = json.loads(path.read_text()) if path.exists() else {}
        try:
            if action == "apply":
                with (JOBS / "apply.lock").open("a") as apply_lock:
                    fcntl.flock(apply_lock, fcntl.LOCK_EX)
                    apply(folder, state, run, index)
            elif state.get("status") not in {"ready", "applied", "applying"}:
                feedback = state.get("review") or state.get("error", "")
                state = {"status": "preparing", "pid": os.getpid()}
                save(folder, state)
                prepare(folder, state, run, index, feedback)
        except Exception as error:
            if state.get("status") != "applied":
                state.update(status="failed", error=str(error)[:2500] or type(error).__name__)
                save(folder, state)
            raise


if __name__ == "__main__":
    main(*sys.argv[1:])
