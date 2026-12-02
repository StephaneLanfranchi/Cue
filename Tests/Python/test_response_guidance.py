"""Cue discovers writing guides in the selected workspace for each CLI."""
from localization import tr
import json
import os
from pathlib import Path
from tempfile import TemporaryDirectory
import unittest
from unittest.mock import patch

import runtime_events


class ResponseGuidanceTests(unittest.TestCase):
    def test_scoped_guides_and_native_personal_files(self):
        with TemporaryDirectory() as tmp:
            base = Path(tmp).resolve()
            project = base / "repo"
            nested = project / "app"
            nested.mkdir(parents=True)
            (project / ".git").mkdir()
            (nested / ".claude").mkdir()
            codex, claude = base / "codex", base / "claude"
            codex.mkdir()
            claude.mkdir()
            ordered = [project / "AGENTS.override.md", project / "CLAUDE.md", nested / "AGENTS.md", nested / ".claude/CLAUDE.md"]
            for path in [*ordered, codex / "AGENTS.md", claude / "CLAUDE.md", project / "AGENTS.md", base / "CLAUDE.md"]:
                path.write_text(str(path))
            with patch.dict(os.environ, {"CODEX_HOME": str(codex), "CLAUDE_CONFIG_DIR": str(claude)}):
                for agent, personal in [("Codex", codex / "AGENTS.md"), ("Claude Code", claude / "CLAUDE.md")]:
                    text = runtime_events.response_guidance(agent, nested)
                    guides = json.loads(text.split(tr("\nApplicable instructions:\n"))[1])
                    self.assertEqual([g["text"] for g in guides], [str(p) for p in [personal, *ordered]])
                    self.assertNotIn(str(base / "CLAUDE.md"), text)
                    self.assertNotIn(str(project / "AGENTS.md"), text)

    def test_without_project_uses_only_personal_guide(self):
        with TemporaryDirectory() as tmp:
            base = Path(tmp).resolve()
            (base / "Discussions").mkdir()
            (base / "AGENTS.md").write_text("outside")
            with patch.dict(os.environ, {"CODEX_HOME": str(base / "settings")}):
                self.assertEqual(runtime_events.response_guidance("Codex", base / "Discussions"), "")
