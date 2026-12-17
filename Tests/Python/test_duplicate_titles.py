import json
import unittest

from planning import step_assignments as assignments
from shared_plan import parse_steps


DUPLICATE_PAIRS = (
    ("Review  login", "Review login"),
    ("Review login", "Review\tlogin"),
    ("Review login", "Review\u00a0login"),
    ("Review login", "REVIEW LOGIN"),
    ("Straße", "STRASSE"),
    ("Re\u0301sume\u0301", "Résumé"),
)


def add_titles(steps, *titles):
    assignments.edit(steps, "UpdateSharedPlan", {"add": list(titles), "changes": []},
                     "Codex", {"Codex": ""}, set())


def parse_titles(*titles):
    return parse_steps(json.dumps([{"title": title, "status": "todo"} for title in titles]))


class DuplicateTitleTests(unittest.TestCase):
    def test_chat_rejects_duplicate_of_existing_step(self):
        for existing, added in DUPLICATE_PAIRS:
            with self.subTest(existing=existing, added=added):
                steps = [{"title": existing, "status": "todo"}]
                with self.assertRaises(ValueError):
                    add_titles(steps, added)

    def test_chat_rejects_duplicates_in_one_update(self):
        for pair in DUPLICATE_PAIRS:
            with self.subTest(pair=pair), self.assertRaises(ValueError):
                add_titles([], *pair)

    def test_editor_rejects_duplicates(self):
        for pair in DUPLICATE_PAIRS:
            with self.subTest(pair=pair), self.assertRaises(ValueError):
                parse_titles(*pair)

    def test_distinct_titles_are_accepted(self):
        titles = ["Review login", "Review logout", "Resume", "Résumé", "Test x²", "Test x2", "Test Ａ", "Test A"]
        steps = []
        add_titles(steps, *titles)
        self.assertEqual([step["title"] for step in steps], titles)
        self.assertEqual([step["title"] for step in parse_titles(*titles)], titles)

    def test_only_outer_whitespace_is_stripped(self):
        title = "  Review  login\tand\u00a0logout  "
        expected = "Review  login\tand\u00a0logout"
        steps = []
        add_titles(steps, title)
        self.assertEqual(steps[0]["title"], expected)
        self.assertEqual(parse_titles(title)[0]["title"], expected)
