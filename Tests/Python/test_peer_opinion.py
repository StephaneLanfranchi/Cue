import json
import os
import sqlite3
from tempfile import TemporaryDirectory
import unittest
from pathlib import Path
from unittest.mock import patch
from uuid import uuid4

import peer_opinion as opinion


class PeerOpinionTests(unittest.TestCase):
    def setUp(self):
        self.db = sqlite3.connect(":memory:", isolation_level=None)
        self.addCleanup(self.db.close)
        folder = TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.project = Path(folder.name)
        profiles = patch.dict(os.environ, {"CODEX_HOME": str(self.project / "codex"),
                                          "CLAUDE_CONFIG_DIR": str(self.project / "claude")})
        profiles.start()
        self.addCleanup(profiles.stop)
        self.req = dict(id=str(uuid4()), project=str(self.project), thread="private-thread", anchor="message-5-code-1",
                        agent="Codex", question="Quel résultat ?", shared="Extrait de code\n[1, 2].count", model="")

    def test_only_previewed_text_goes_to_the_recipient(self):
        for agent in ("Claude Code", "Codex"):
            req = dict(self.req, agent=agent, id=str(uuid4()))
            def stream(args, prompt, cwd, timeout, turn):
                self.assertEqual(list(Path(cwd).iterdir()), [])
                self.assertEqual(prompt, req["question"] + "\n\n" + req["shared"])
                self.assertNotIn(req["project"], args)
                self.assertNotIn("resume", args)
                if agent == "Codex":
                    self.assertIn("--ephemeral", args)
                    self.assertIn("shell_tool", args)
                    Path(args[args.index("-o") + 1]).write_text("Deux.")
                    turn.codex_done = True
                else:
                    self.assertIn("--no-session-persistence", args)
                    self.assertEqual(args[args.index("--tools") + 1], "")
                    turn.result = {"result": "Deux."}
            with patch.object(opinion.runtime_events, "stream", side_effect=stream) as provider:
                opinion.handle(self.db, req)
                opinion.handle(self.db, req)
                provider.assert_called_once()
            self.assertEqual(self.db.execute("SELECT anchor,agent,response,status FROM cue_opinions WHERE id=?",
                                             (req["id"],)).fetchone(), (req["anchor"], agent, "Deux.", "completed"))

    def test_each_send_uses_current_files_regardless_of_client_selection(self):
        first, second = self.project / "AGENTS.md", self.project / "CLAUDE.md"
        first.write_text("Original")
        second.write_text("Priority rule")
        for agent, legacy in [("Codex", {}), ("Claude Code", {"guides": "[]"}),
                              ("Codex", {"guides": '[{"label":"X","text":"Untrusted"}]'})]:
            with self.subTest(agent=agent, legacy=legacy):
                snapshot = opinion.preview_guides(agent, str(self.project))
                updated = str(uuid4())
                first.write_text(updated)
                req = dict(self.req, id=str(uuid4()), agent=agent, **legacy)
                with patch.object(opinion, "consult", return_value="Avis") as consult:
                    opinion.handle(self.db, req)
                context = json.loads(consult.call_args.args[3])
                self.assertEqual([g["text"] for g in context["instructions"]], [updated, "Priority rule"])
                stored, = self.db.execute("SELECT shared FROM cue_opinions WHERE id=?", (req["id"],)).fetchone()
                self.assertIn(updated, stored)
                self.assertIn("Priority rule", stored)
                self.assertNotIn(snapshot[0]["text"], stored)
                self.assertNotIn("Untrusted", stored)

    def test_unreadable_guide_blocks_dispatch(self):
        for content in [b"\xff", b"\0"]:
            (self.project / "AGENTS.md").write_bytes(content)
            with patch.object(opinion, "consult") as provider, self.assertRaisesRegex(ValueError, "AGENTS.md"):
                opinion.handle(self.db, self.req)
            provider.assert_not_called()

    def test_error_stays_under_its_source(self):
        with patch.object(opinion, "consult", side_effect=RuntimeError("Compte indisponible")), self.assertRaises(RuntimeError):
            opinion.handle(self.db, self.req)
        self.assertEqual(self.db.execute("SELECT anchor,status,response FROM cue_opinions").fetchone(),
                         (self.req["anchor"], "failed", "Compte indisponible"))

    def test_empty_or_oversized_context_never_dispatches(self):
        for field, value in [("agent", "Ensemble"), ("question", "   "), ("shared", "é" * 48001)]:
            with patch.object(opinion, "consult") as provider, self.assertRaises(ValueError):
                opinion.handle(self.db, dict(self.req, **{field: value}))
            provider.assert_not_called()
