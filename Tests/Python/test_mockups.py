import json
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

from discussions import inline_questions
import runtime_events as runtime


class MockupTests(unittest.TestCase):
    def test_both_agents_publish_complete_mockup_outside_prose_budget(self):
        html = "<!doctype html><pre>\n```\n</pre>" + "<p>Example</p>" * 100
        output = {"message": "Aperçu", "mockup_html": html, "cue_question": None}

        def stream(args, prompt, cwd, timeout, turn):
            self.assertIn(inline_questions.MOCKUP_FORMAT, prompt)
            if args[0] == "claude":
                schema = json.loads(args[args.index("--json-schema") + 1])
                self.assertEqual(schema["properties"]["message"]["maxLength"], 39)
                turn.result = {"structured_output": output}
            else:
                schema = json.loads(Path(args[args.index("--output-schema") + 1]).read_text())
                Path(args[args.index("-o") + 1]).write_text(json.dumps(output))
                turn.consume(json.dumps({"type": "turn.completed"}))
            self.assertIn("mockup_html", schema["required"])

        guide = [{"label": "Personal", "text": "Aim for under 40 characters per message."}]
        with tempfile.TemporaryDirectory() as tmp, patch.object(runtime, "stream", side_effect=stream), \
                patch.object(runtime, "response_guides", return_value=guide):
            for agent in ("Claude Code", "Codex"):
                with self.subTest(agent=agent):
                    answer = runtime.ask(Path(tmp), agent, "Une maquette", "", Path(tmp), 1, False, None, None,
                                         interactive_parent=1)
                    self.assertEqual(answer, f"Aperçu\n\n````cue-prototype\n{html}\n````")

    def test_ordinary_replies_questions_and_reviews(self):
        self.assertEqual(inline_questions.unpack({"message": "OK", "mockup_html": None}), "OK")
        question = {"title": "Quelle vue ?"}
        answer = inline_questions.unpack({"message": "", "cue_question": question, "mockup_html": "<p>Test</p>"})
        self.assertEqual(json.loads(answer), {"cue_question": question})
        review = {"properties": {"message": {"type": "string"}}}
        self.assertNotIn("mockup_html", inline_questions.output_schema(review)["properties"])
