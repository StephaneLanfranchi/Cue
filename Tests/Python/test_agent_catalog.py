"""Contract shared by the native composer, model discovery and delivery."""

from types import SimpleNamespace
import unittest
from unittest.mock import patch

from agents.catalog import AGENTS, BY_NAME
from agents import account_status, direct
import mailbox_relay as relay
import runtime_events
from Scripts import generate_agents


class AgentCatalogTests(unittest.TestCase):
    def test_native_catalog_and_assets(self):
        self.assertEqual(generate_agents.OUTPUT.read_text(), generate_agents.swift_catalog(),
                         "Run python3 -B Scripts/generate_agents.py")
        assets = generate_agents.ROOT / "Cue/Resources/Assets.xcassets"
        for field in ("name", "address", "program", "code", "icon"):
            self.assertEqual(len({getattr(agent, field) for agent in AGENTS}), len(AGENTS), field)
        self.assertEqual(set(BY_NAME), {"Claude Code", "Codex"} | set(direct.CLIENTS) | set(runtime_events.ACP_CLIENTS))
        for agent in AGENTS:
            self.assertRegex(agent.address, r"^[a-z][a-z0-9]*$")
            self.assertNotIn(agent.address, {"user", "ensemble"})
            self.assertRegex(agent.program, r"^[a-z0-9-]+$")
            self.assertNotEqual(agent.program, "cue-user")
            self.assertRegex(agent.code, r"^[0-9]$")
            self.assertTrue((assets / f"tabler-{agent.icon}.imageset" / "Contents.json").is_file())

    def test_routes_and_waits(self):
        self.assertEqual(relay.MODES["group-1234567"], [agent.address for agent in AGENTS])
        self.assertEqual(relay.MODES["group-1234"], ["claude", "codex", "gemini", "cursor"])
        for agent in AGENTS:
            self.assertEqual(relay.MODES["address-" + agent.address], [agent.address])
            peer = next(other for other in AGENTS if other != agent)
            for alias in (agent.name, agent.mention, agent.source):
                if alias:
                    text = f"@{peer.mention} wait for @{alias}."
                    self.assertEqual(relay.wait_clauses(text, relay.NAMES)[0], {peer.address: [agent.address]})

    def test_new_direct_client_uses_its_own_command_and_decoder(self):
        agent = SimpleNamespace(name="Example", command="example")
        client = direct.DirectClient(("--read-only",), lambda turn: turn.result["text"])
        turn = runtime_events.Turn(None, agent.name)

        def reply(args, *_, **kwargs):
            self.assertEqual(args, ["example", "--read-only", "--model", "demo"])
            turn.consume('{"type":"result","text":"Hello"}')

        with patch.dict(BY_NAME, {agent.name: agent}), patch.dict(direct.CLIENTS, {agent.name: client}), \
             patch.object(runtime_events, "stream", side_effect=reply):
            self.assertEqual(runtime_events.invoke(None, turn, "Hi", "demo", None, False, None, None), "Hello")

    def test_one_opencode_scan_keeps_named_recipients_separate(self):
        output = "xai/grok-4\nopenrouter/deepseek/deepseek-chat\nother/grok-4\nstartup message\n"
        with patch.object(account_status.shutil, "which", return_value="/opencode"), \
             patch.object(account_status.subprocess, "run", return_value=SimpleNamespace(stdout=output)) as run:
            catalogs = account_status.agent_catalogs("opencode")
        run.assert_called_once()
        self.assertEqual([item["id"] for item in catalogs["Grok"]["models"]], ["xai/grok-4"])
        self.assertEqual([item["id"] for item in catalogs["DeepSeek"]["models"]], ["openrouter/deepseek/deepseek-chat"])
        self.assertEqual(len(catalogs["OpenCode"]["models"]), 3)

    def test_unsupported_provider_cannot_launch_codex(self):
        agent = SimpleNamespace(name="Example", command="example")
        with patch.dict(BY_NAME, {agent.name: agent}), patch.object(runtime_events, "stream") as stream, \
             patch.object(account_status.shutil, "which", return_value="/example"), \
             patch.object(account_status, "codex_rpc") as rpc:
            self.assertEqual(account_status.agent_models(agent.name), {"installed": True, "models": []})
            rpc.assert_not_called()
            for name in (agent.name, "Unknown"):
                with self.assertRaises(ValueError):
                    runtime_events.invoke(None, SimpleNamespace(agent=name), "", "", None, False, None, None)
            stream.assert_not_called()
