from contextlib import closing
import json
from pathlib import Path
import sqlite3
import tempfile
import time
import unittest

from agents import account_status as limits
from localization import tr


class CodexSessionsTests(unittest.TestCase):
    def test_disk_catalogue_without_shared_server(self):
        with tempfile.TemporaryDirectory() as directory:
            home = Path(directory)
            now = int(time.time())
            source = json.dumps({"subagent": {"thread_spawn": {}}})
            with closing(sqlite3.connect(home / "state_5.sqlite")) as db, db:
                db.execute("""CREATE TABLE threads(id,source,thread_source,name,agent_nickname,title,
                                                   updated_at,cwd,archived)""")
                db.executemany("INSERT INTO threads VALUES(?,?,?,?,?,?,?,?,?)", [
                    (key, source, "subagent", None, "Relecture", "", now, project, archived)
                    for key, project, archived in [
                        ("child", "/p", 0), ("other", "/p2", 0), ("old", "/p", 1),
                        ("live", "/p", 0), ("relay", "/p", 0)]])
                db.execute("INSERT INTO threads VALUES(?,?,?,?,?,?,?,?,?)",
                           ("exec", "exec", "user", "Analyse", None, "", now, "/p", 0))
            with closing(sqlite3.connect(home / "thread_history_1.sqlite")) as db, db:
                db.execute("CREATE TABLE thread_turns(thread_id,rollout_ordinal,status,completed_at,started_at)")
                db.executemany("INSERT INTO thread_turns VALUES(?,?,?,?,?)",
                               [("child", 1, "completed", now, now), ("child", 2, "inProgress", None, now),
                                ("exec", 1, "completed", now, now)])
                db.execute("ALTER TABLE thread_turns ADD COLUMN turn_id")
                db.execute("UPDATE thread_turns SET turn_id=rollout_ordinal")
                db.execute("CREATE TABLE thread_items(thread_id,turn_id,item_id,item_type,item_json,rollout_ordinal)")
                item = json.dumps({"status": "inProgress", "command": "nl -ba Review.swift"})
                db.executemany("INSERT INTO thread_items VALUES(?,?,?,?,?,?)", [
                    ("child", turn, name, "commandExecution", item, turn) for turn, name in [(1,"stale"), (2,"active")]])
            sessions = {"live": {"status": "blocked"}}
            limits.codex_recorded(Path("/p"), home, sessions, {"relay"})
            self.assertEqual(sessions["child"]["tasks"], [{"id":"active","kind":"tool","status":"running","title":tr("Read ") + "Review.swift"}])
            self.assertEqual(set(sessions), {"live", "child", "exec"})
            self.assertEqual(sessions["live"]["status"], "blocked")
            self.assertEqual((sessions["child"]["kind"], sessions["child"]["status"]), ("subagent", "recordedRunning"))
            self.assertEqual((sessions["exec"]["kind"], sessions["exec"]["status"]), ("background", "completed"))

    def test_live_subagent_without_parent_metadata(self):
        item = {"id": "child", "source": {"subAgent": {"threadSpawn": {}}}}
        self.assertEqual(limits.codex_session(item, "running", 1)["kind"], "subagent")
        item["source"] = {"subAgent": {"other": "guardian"}}
        self.assertIsNone(limits.codex_session(item, "running", 1))
