import string
import unittest

from localization import messages_for
import mailbox_relay as relay


class LocalizationTests(unittest.TestCase):
    def test_regional_languages_and_english_fallback(self):
        french = messages_for("fr")
        self.assertEqual(french["Subagent"], "Sous-agent")
        for language in ("fr-FR", "fr_CA.UTF-8"):
            self.assertEqual(messages_for(language), french)
        for language in ("en_US.UTF-8", "de-DE"):
            self.assertEqual(messages_for(language).get("Subagent", "Subagent"), "Subagent")

    def test_translations_preserve_numbered_fields(self):
        def fields(text):
            return sorted(part for _, part, _, _ in string.Formatter().parse(text)
                          if part is not None and part.isdecimal())

        for source, translation in messages_for("fr").items():
            if "{0}" in source:
                with self.subTest(source=source):
                    self.assertEqual(fields(source), fields(translation))

    def test_explicit_waits_in_either_language(self):
        members = [relay.CLAUDE, relay.CODEX, relay.GEMINI]
        for text in ("@Claude wait for replies from @Codex and @Gemini.",
                     "@Claude attends les retours de @Codex et @Gemini."):
            self.assertEqual(relay.wait_clauses(text, members)[0], {relay.CLAUDE: members[1:]})
        self.assertEqual(relay.wait_clauses("@Claude do not wait for @Codex.", members)[0], {})
