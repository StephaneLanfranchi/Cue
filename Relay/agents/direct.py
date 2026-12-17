"""Read-only clients that stream events and finish with a JSON result."""

from dataclasses import dataclass
from typing import TYPE_CHECKING, Callable

from localization import tr

if TYPE_CHECKING:
    from runtime_events import Turn


@dataclass(frozen=True)
class DirectClient:
    arguments: tuple[str, ...]
    answer: Callable[["Turn"], str]
    observe: Callable[["Turn", dict], None] | None = None


def gemini_event(turn, event):
    kind = event.get("type")
    if kind == "message" and event.get("role") == "assistant" and isinstance(event.get("content"), str):
        turn.direct_text.append(event["content"])
    if kind in ("tool_use", "tool_result") and isinstance(event.get("tool_id"), str):
        status = "running" if kind == "tool_use" else ("failed" if event.get("status") == "error" else "completed")
        turn.task(event["tool_id"], event.get("tool_name"), status, "tool")


def gemini_answer(turn):
    if turn.result.get("status") != "success":
        raise RuntimeError(tr("Gemini did not finish the request."))
    return "".join(turn.direct_text).strip()


def cursor_answer(turn):
    if turn.result.get("is_error") or turn.result.get("subtype") not in (None, "success"):
        raise RuntimeError(tr("Cursor Agent did not finish the request."))
    return (turn.result.get("result") or "").strip()


CLIENTS = {
    "Gemini": DirectClient(
        ("--approval-mode", "default", "--allowed-tools", "read_file",
         "--allowed-mcp-server-names", "cue-no-servers", "--extensions", "none", "--output-format", "stream-json"),
        gemini_answer, gemini_event,
    ),
    "Cursor Agent": DirectClient(("--print", "--mode", "ask", "--output-format", "stream-json"), cursor_answer),
}
