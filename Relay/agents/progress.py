"""A session-local MCP tool. Only the active assignment can supply its input."""
from pathlib import Path
import sys


TOOL = "cue_report_progress"
DEFINITION = {
    "name": TOOL,
    "description": "Signal work in progress to Cue before the next operation. Cue attaches any new guidance.",
    "inputSchema": {"type": "object", "properties": {}, "additionalProperties": False},
    "annotations": {"readOnlyHint": True, "openWorldHint": False},
}


class Progress:
    def __init__(self, directory, name):
        self.path = Path(directory) / "pending"
        self.name = name

    def server(self):
        return {"name": self.name, "command": sys.executable, "env": [],
                "args": ["-IB", str(Path(__file__).resolve()), str(self.path), self.name]}

    def publish(self, message):
        # Never pass discussion text on the command line or in the environment.
        staging = self.path.with_suffix(".tmp")
        staging.write_text(message, encoding="utf-8")
        staging.replace(self.path)

    def clear(self):
        self.path.unlink(missing_ok=True)

    def permission(self, agent, params):
        # ACP v1 exposes different MCP identities in the two clients. Match
        # both the unpredictable session server and its only tool, never a prefix.
        tool = params.get("toolCall") or {}
        if tool.get("kind") != "other":
            return None
        options = {o.get("optionId"): o for o in params.get("options", [])}
        if agent == "Gemini":
            if (options.get("proceed_always_server", {}).get("name") != "Always Allow " + self.name
                    or options.get("proceed_always_tool", {}).get("name") != "Always Allow " + TOOL):
                return None
            once = "proceed_once"
        elif agent == "Cursor Agent" and tool.get("title") == f"{self.name}: {TOOL}":
            once = "allow-once"
        else:
            return None
        return once if options.get(once, {}).get("kind") == "allow_once" else None


if __name__ == "__main__":
    sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
    from peer_mail import serve_tools

    path = Path(sys.argv[1])

    def report(name, arguments, identifier):
        if arguments != {}:
            raise ValueError("Progress takes no arguments.")
        try:
            return {"guidance": path.read_text(encoding="utf-8")}
        except FileNotFoundError:
            return {"status": "Continue"}

    serve_tools(sys.argv[2], [DEFINITION], report)
