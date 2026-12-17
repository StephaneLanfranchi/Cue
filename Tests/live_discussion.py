"""Opt-in live CLI check. Uses provider quota and a disposable Cue project."""
from concurrent.futures import ThreadPoolExecutor
from contextlib import closing
import os
from pathlib import Path
import secrets
import sqlite3
import sys
import tempfile

os.environ["CUE_LANGUAGE"] = "en"
sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "Relay"))
import mailbox_relay as relay
import runtime_events


def verify(agent, from_codex=False, follow=False):
    with closing(relay.open_mailbox()) as db:
        project = relay.ROOT / agent
        project.mkdir()
        other = relay.CODEX if from_codex or agent == relay.CLAUDE else relay.CLAUDE
        relay.prepare_project(db, project, [agent, other])
        (project / "release.txt").write_text("Draft V1")
        (project / "status.txt").write_text("Approved")
        prompt = ("First read release.txt in this directory. In a separate step, read status.txt. "
                  "Report the release contents if approved. If the user changes the release "
                  "file while you work, read the corrected filename instead and report only its contents. "
                  "Do not list or search the directory, access the discussion, or modify anything.")
        filename = secrets.token_hex(6) + ".txt"
        if follow:
            prompt += (" Use the release filename published in the linked Review thread as the approved filename."
                       " Cue will supply that context automatically.")
            anchor = relay.publish_mail(db, project, relay.USER, [other], "Review the release filename.",
                                        thread="review", topic="mac-chat-address-" + other, intent="task")
            ref = dict(title="Review", scope="live", text="", sourceMessageID=anchor,
                       location=relay.discussion_location(*relay.discussion_address(db, anchor)))
            sources = relay.live_sources(db, project, "release", [ref])
            prompt += "\n" + relay.reference_context([ref])
        if from_codex:
            prompt += " Treat the filename Codex announces in this conversation as my correction."
        request = relay.publish_mail(db, project, relay.USER, [agent], prompt, thread="release",
                                     topic="mac-chat-address-" + agent, intent="task")
        if from_codex:
            # Stage a real reply and release it only after the receiving agent starts a tool.
            (project / "candidate.txt").write_text("V1: release.txt\nV2: " + filename)
            choice = ("Read only candidate.txt and select V2. Reply with just "
                      "'Use <filename> instead of release.txt.' Do not access any other files.")
            parent = relay.publish_mail(db, project, relay.USER, [other], choice, thread="release",
                                        topic="mac-chat-address-" + other, intent="task")
            peer_live = relay.LiveDiscussion(lambda: relay.shared_messages(db, project, "release", parent))
            reply = relay.ask(other, choice, {}, cwd=project, request_id=parent, live=peer_live)
            if filename not in reply:
                raise RuntimeError("Codex did not select V2.")
        code = None

        def read():
            nonlocal code
            # ACP deliberately omits tool arguments. Require actual activity.
            if code is None and runtime.execute("""SELECT 1 FROM turns t WHERE request_id=?
                AND session_id IS NOT NULL AND EXISTS (
                    SELECT 1 FROM turn_steps e WHERE e.turn_id=t.id AND (e.title LIKE '%release.txt%' OR ?))""",
                (request, relay.NAMES[agent] in runtime_events.ACP_CLIENTS)).fetchone():
                code = secrets.token_hex(5)
                (project / filename).write_text(code)
                if from_codex:
                    relay.publish_mail(db, project, other, [relay.USER], reply, parent=parent)
                elif follow:
                    relay.publish_mail(db, project, other, [relay.USER],
                                       "The approved release filename is " + filename, parent=anchor)
                else:
                    relay.publish_mail(db, project, relay.USER, [other], "Correction for the current release. "
                                       "Use " + filename + " instead of release.txt.",
                                       thread="release", topic="mac-chat-address-" + other, intent="reply")
            return relay.shared_messages(db, project, "release", request)

        with closing(sqlite3.connect(relay.ROOT / "runtime.sqlite3", isolation_level=None)) as runtime:
            live = relay.LiveDiscussion(read)
            if follow:
                live.read_references = lambda: relay.reference_updates(db, sources)
            answer = relay.ask(agent, prompt, {}, cwd=project, request_id=request,
                               interactive_parent=request, live=live)
            matched = code is not None and code in answer
            count, sessions = runtime.execute("""SELECT count(*), count(DISTINCT session_id)
                FROM turns WHERE request_id=? AND agent=?""", (request, relay.NAMES[agent])).fetchone()
        print(f"{agent}: used corrected file={matched}, input acknowledged={bool(live.confirmed)}, "
              f"turns={count}, sessions={sessions}", flush=True)
        return matched and bool(live.confirmed) and count == sessions == 1


if __name__ == "__main__":
    from_codex = sys.argv[1:2] == ["--from-codex"]
    follow = sys.argv[1:2] == ["--reference"]
    agents = sys.argv[2:] if from_codex or follow else sys.argv[1:] or list(relay.NAMES)
    if follow and not agents:
        sys.exit("Specify the agent to test after --reference.")
    if from_codex and (len(agents) != 1 or relay.CODEX in agents):
        sys.exit("Specify one agent other than codex after --from-codex.")
    if not set(agents) <= relay.NAMES.keys():
        sys.exit("Choose from " + ", ".join(relay.NAMES))
    with tempfile.TemporaryDirectory() as folder, ThreadPoolExecutor(max_workers=4) as pool:
        relay.ROOT = Path(folder).resolve()
        relay.MAILBOX = relay.ROOT / "mailbox.sqlite3"
        with closing(sqlite3.connect(relay.ROOT / "runtime.sqlite3")) as runtime:
            runtime_events.prepare(runtime)
        checks = {name: pool.submit(verify, name, from_codex, follow) for name in agents}
        failed = []
        for name, result in checks.items():
            try:
                if not result.result():
                    failed.append(name)
            except Exception as error:
                print(name, str(error) if isinstance(error, RuntimeError) else type(error).__name__)
                failed.append(name)
        sys.exit(bool(failed))
