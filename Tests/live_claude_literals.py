"""Opt-in Claude Code check for literal notation in Cue chat. Uses real model quota."""
import os
from pathlib import Path
import re
import sys
import tempfile
from unittest.mock import patch

os.environ["CUE_LANGUAGE"] = "fr"
sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "Relay"))
import runtime_events as runtime
from discussions.live import LiveDiscussion


def verify(root, request, prompt, literal):
    answer = runtime.ask(root, "Claude Code", prompt, "", root, request, False, None, None,
                         interactive_parent=request, live=LiveDiscussion(lambda: []))
    blocks = re.split(r"(?m)^[ \t]*`{3,}[^`\n]*$", answer)
    prose = "\n".join(blocks[::2])
    assert "[[bs-" not in answer and len(blocks) % 2 == 1, answer
    assert literal not in prose and any(literal in block for block in blocks[1::2]), answer
    if request == 1:
        assert "Résumé" in prose and "Resume" in prose and r"\u" not in prose, answer
    else:
        assert len(blocks) == 3 and blocks[1].strip("\n") == literal, answer
    print(answer, flush=True)


if __name__ == "__main__":
    with tempfile.TemporaryDirectory() as tmp, patch.object(runtime, "response_guides", return_value=[]):
        verify(Path(tmp), 1,
               r"Les titres « Résumé » et « Re\u0301sume\u0301 » doivent compter comme un doublon. "
               "« Resume » reste distinct. Explique ce test à un utilisateur en une phrase. Ajoute ensuite "
               "un exemple Python minimal contenant la séquence d'échappement exacte de l'accent pour un "
               "développeur. N'utilise aucun outil.", r"Re\u0301sume\u0301")
        lines = "\n".join([r"\d+\s+", r"\\server\share", r"\xE9"])
        verify(Path(tmp), 2, "Recopie exactement ces trois lignes dans un seul bloc de code texte, sans outil.\n"
               + lines, lines)
