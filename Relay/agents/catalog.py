"""Stable identities shared with Cue. Append agents in delivery order."""

from dataclasses import dataclass


@dataclass(frozen=True)
class Agent:
    name: str
    mention: str
    command: str
    program: str
    code: str
    icon: str
    color: str
    source: str = ""

    @property
    def address(self):
        return self.mention.lower()


# Names, addresses, programs, order and single-digit codes persist in user data.
AGENTS = (
    Agent("Claude Code", "Claude", "claude", "claude-code", "1", "messages", "claudeSeries", "Claude Code"),
    Agent("Codex", "Codex", "codex", "codex-cli", "2", "terminal-2", "codexSeries", "Codex"),
    Agent("Gemini", "Gemini", "gemini", "gemini-cli", "3", "layers-intersect", "gemini", "Gemini CLI"),
    Agent("Cursor Agent", "Cursor", "cursor-agent", "cursor-agent", "4", "code", "body", "Cursor"),
    Agent("Grok", "Grok", "opencode", "opencode-grok", "5", "world", "text"),
    Agent("DeepSeek", "DeepSeek", "opencode", "opencode-deepseek", "6", "search", "gemini"),
    Agent("OpenCode", "OpenCode", "opencode", "opencode", "7", "server", "green"),
)
BY_NAME = {agent.name: agent for agent in AGENTS}

# Keep the full provider/model identifier. A named recipient must never
# silently use an unrelated model from OpenCode's default provider.
MODEL_PREFIXES = {
    "Grok": ("xai/grok-", "opencode/grok-", "openrouter/x-ai/grok-"),
    "DeepSeek": ("deepseek/deepseek-", "opencode/deepseek-", "openrouter/deepseek/deepseek-"),
}


def accepts_model(agent, model):
    return agent not in MODEL_PREFIXES or model.startswith(MODEL_PREFIXES[agent])
