from localization import tr
import json
import os
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch
import uuid

import runtime_events as runtime


class GeneratedImageTests(unittest.TestCase):
    def test_only_new_images_from_the_resumed_session_are_attached(self):
        with tempfile.TemporaryDirectory() as scratch, patch.dict(os.environ, CODEX_HOME=scratch):
            root = Path(scratch)
            session = str(uuid.uuid4())
            folder = root / 'generated_images' / session
            folder.mkdir(parents=True)
            (folder / 'previous.png').write_bytes(b'previous')
            linked = folder / 'with space.png'
            omitted = folder / 'omitted.png'

            def stream(args, prompt, cwd, timeout, turn):
                self.assertIn(runtime.GRAPH_INSTRUCTIONS, prompt)
                for file in (linked, omitted):
                    file.write_bytes(b'fixture')
                (folder / 'empty.png').touch()
                (folder / 'alias.png').symlink_to(omitted)
                turn.consume(json.dumps({'type': 'thread.started', 'thread_id': session}))
                turn.consume(json.dumps({'type': 'turn.completed'}))
                answer = {'message': f'![Illustration](<{linked.as_uri()}>)', 'cue_question': None}
                Path(args[args.index('-o') + 1]).write_text(json.dumps(answer))

            with patch.object(runtime, 'stream', side_effect=stream):
                answer = runtime.ask(root, 'Codex', 'Génère deux images', '', root, 21, False, session, None, interactive_parent=21)
            self.assertEqual(answer, f'![Illustration](<{linked.as_uri()}>)\n\n' + tr('![Generated image](<{0}>)').format(omitted.as_uri()))

    def test_missing_folder_and_invalid_session(self):
        with tempfile.TemporaryDirectory() as scratch, patch.dict(os.environ, CODEX_HOME=scratch):
            for session in [None, '../outside', str(uuid.uuid4())]:
                self.assertEqual(runtime.generated_images(session), set())
