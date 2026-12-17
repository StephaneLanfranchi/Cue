"""Cue discovers writing guides in the selected workspace for each CLI."""
from localization import tr
import json
import os
from pathlib import Path
from tempfile import TemporaryDirectory
import unittest
from unittest.mock import patch

import runtime_events
import shared_plan
from agents.catalog import AGENTS
from discussions import inline_questions
from discussions.live import LiveDiscussion


class ResponseGuidanceTests(unittest.TestCase):
    def test_claude_literal_code_survives_structured_and_plain_replies(self):
        literal = r"Re\u0301sume\u0301"
        request = f"Recopie exactement {literal} dans un bloc Python."
        message = 'Résumé\n\n```python\ns = "' + literal + '"\npath = r"C:\\\\temp"\n```'
        for structured in (True, False):
            def reply(args, prompt, cwd, timeout, turn):
                marker = f"[[bs-{turn.id[:8]}]]"
                self.assertIn(marker, args[args.index("--append-system-prompt") + 1])
                self.assertIn(request, prompt)
                encoded = message.replace("\\", marker)
                turn.result = ({"structured_output": {"message": encoded, "cue_question": None}}
                               if structured else {"result": encoded})

            with self.subTest(structured=structured), TemporaryDirectory() as tmp, \
                    patch.object(runtime_events, "response_guides", return_value=[]), \
                    patch.object(runtime_events, "stream", side_effect=reply):
                root = Path(tmp)
                answer = runtime_events.ask(root, "Claude Code", request, "", root, 1, False, None, None,
                                            interactive_parent=1)
                self.assertEqual(answer, message)

    def test_only_the_requested_code_marker_is_restored(self):
        marker = "[[bs-abc]]"
        prose = "Résumé et `" + marker + "`\r\n"
        block = "````text\r\n```\r\n" + marker + "u00E9 [[bs-other]] é\r\n````\r\n"
        tail = "```python\nx = 'Ré'\n```"
        output = {"message": prose + block + tail, "mockup_html": "<p>" + marker + "</p>"}
        answer = inline_questions.unpack(output, backslash=marker)
        self.assertTrue(answer.startswith(prose + block.replace(marker, "\\") + tail))
        self.assertIn(output["mockup_html"], answer)
        self.assertIn(block, inline_questions.unpack(output))

    def test_plain_language_in_every_agent_and_plan_editor(self):
        literal = r"Re\u0301sume\u0301"
        with TemporaryDirectory() as tmp, patch.object(runtime_events, "response_guides", return_value=[]):
            root = Path(tmp)
            for agent in AGENTS:
                for mode in ("chat", "task", "editor"):
                    with self.subTest(agent=agent.name, mode=mode):
                        turn = runtime_events.Turn(None, agent.name)
                        if mode == "chat":
                            turn.live = LiveDiscussion(lambda: [])
                        # Inspect the final CLI input without spending model quota.
                        with patch.object(runtime_events, "stream", side_effect=StopIteration) as stream:
                            with self.assertRaises(StopIteration):
                                if mode == "editor":
                                    shared_plan.request_plan(turn, agent.name, "", literal)
                                else:
                                    runtime_events.invoke(root, turn, literal, "", root, False, None, None,
                                                          interactive=mode == "chat")
                        args, prompt = stream.call_args.args[:2]
                        self.assertIn(literal, prompt)
                        self.assertEqual("\n".join([prompt, *args]).count(runtime_events.PLAIN_LANGUAGE), 1)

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
