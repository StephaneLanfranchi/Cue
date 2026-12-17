"""Track new public messages for a single active assignment."""
from contextlib import contextmanager
import json
import time
import uuid

from localization import tr
from planning import step_assignments


class LiveDiscussion:
    def __init__(self, read, *, checking=False, thread=None, roster=None, worker=False):
        self.read = read
        self.checking = checking
        self.worker = worker
        self.history = read()
        self.initial = {row["id"]: row.get("questions") for row in self.history}
        self.updates = []
        self.received = []
        self.revision = None
        self.confirmed = None
        self.next_check = 0
        self.thread = thread
        self.roster = roster
        self.plan = None
        self.plan_update = None

    @contextmanager
    def channel(self, turn):
        self.turn = turn
        if self.thread:
            self.plan = step_assignments.observe(turn.db, turn.project, self.thread)
        if self.checking:
            self.step(tr("Checking the draft against the latest messages"), "running")
        self.refresh()
        yield
        self.refresh(force=True)

    def step(self, title, status):
        self.turn.db.execute("INSERT INTO turn_steps(turn_id,observed,title,status) VALUES(?,?,?,?)",
                             (self.turn.id, time.time(), title, status))
        self.turn.update(detail=title)

    def refresh(self, *, force=False):
        now = time.monotonic()
        if not force and now < self.next_check:
            return
        self.next_check = now + 0.25
        # A read receipt alone does not change the content of a discussion.
        updates = [{k: v for k, v in row.items() if k != "awaiting_reply"} for row in self.read()
                   if row["id"] not in self.initial or row.get("questions") != self.initial[row["id"]]]
        if self.thread:
            latest = step_assignments.observe(self.turn.db, self.turn.project, self.thread)
            if latest and latest != self.plan:
                same_revision = self.plan and self.plan["revision"] == latest["revision"]
                self.plan = latest
                # Tool responses already carry the writer's updated snapshot.
                if same_revision or not latest["id"].startswith("chat-" + self.turn.id + "-"):
                    self.plan_update = latest
                else:
                    self.plan_update = None
            if self.plan_update:
                updates.append(self.plan_update)
        if updates == self.updates:
            return
        changed = [row for row in updates if row not in self.updates]
        self.updates = updates
        if not changed:
            return
        self.revision = uuid.uuid4().hex
        latest = changed[-1]
        if latest.get("kind") == "plan":
            self.step(tr("Shared plan updated by {0}").format(latest["author"]), "running")
        elif latest.get("questions"):
            self.step(tr("New question or decision in the discussion"), "running")
        elif latest["author"] == "User":
            self.step(tr("New message from you"), "running")
        else:
            self.step(tr("New reply from {0}").format(latest["author"]), "running")

    def message(self, previous=()):
        rows = [row for row in self.updates if row not in previous]
        return (tr("Cue shared discussion update. Continue your original assignment. Adapt remaining work to relevant "
                   "user corrections and decisions. Other assignments and agent replies are context only. "
                   "Do not repeat completed actions, expand permissions or reply separately to this update.\n")
                + json.dumps({"revision": self.revision, "messages": rows}, ensure_ascii=False)
                + (tr("\nKeep working only on your assigned step. Return only the original JSON with summary and files.")
                   if self.worker else ""))

    def acknowledge(self, revision, rows=None):
        if not revision or not self.unread:
            return
        if rows is None:
            if revision != self.revision:
                return
            rows = self.updates
        # A late receipt only confirms what was in that delivery, never a later decision.
        self.received = [row for row in self.updates if row in self.received or row in rows]
        if self.received == self.updates:
            self.confirmed = self.revision
            self.step(tr("Discussion update received"), "completed")

    @property
    def unconfirmed_messages(self):
        return [row for row in self.updates if row["kind"] != "plan" and row not in self.received]

    @property
    def unread(self):
        return self.revision != self.confirmed
