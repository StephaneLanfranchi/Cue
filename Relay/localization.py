"""Translate relay messages using Cue's app language or the standalone CLI's locale."""
import locale
import os

from translations import fr


def messages_for(language):
    base = language.lower().split(".", 1)[0].replace("_", "-").split("-", 1)[0]
    return {"fr": fr.MESSAGES}.get(base, {})


language = os.environ.get("CUE_LANGUAGE") or locale.getlocale()[0] or "en"
_messages = messages_for(language)


def tr(message):
    return _messages.get(message, message)
