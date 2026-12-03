import json
import os
import sys
from pathlib import Path
from tempfile import TemporaryDirectory
import unittest
from unittest.mock import patch

from agents import extension_catalog


class ExtensionCatalogTests(unittest.TestCase):
    def setUp(self):
        temporary = TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.home = Path(temporary.name)
        mock_home = patch.object(Path, "home", return_value=self.home)
        mock_home.start()
        self.addCleanup(mock_home.stop)
        self.project = self.home / "Project"
        self.project.mkdir()

    def save(self, path, value):
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(json.dumps(value))

    def test_editor_uses_default_profile_registry_and_preserves_agent_only_invocation(self):
        root = self.home / ".vscode/extensions"
        self.save(root / "old/package.json", {"displayName": "Ancienne"})
        self.save(root / "current/package.json", {"displayName": "%label%"})
        self.save(root / "current/package.nls.json", {"label": "Installée"})
        self.save(root / "extensions.json", [{"identifier": {"id": "vendor.current"}, "relativeLocation": "current"}])
        row, = extension_catalog.catalog("Visual Studio Code", self.project)
        self.assertEqual((row["name"], row["source"], row["invocation"]), ("Installée", "Visual Studio Code", ""))
        with self.assertRaises(ValueError):
            extension_catalog.resolve_extension("Visual Studio Code", self.project, row["id"])
        with patch("agents.extension_catalog.subprocess.run") as run:
            extension_catalog.manage("uninstall", "Visual Studio Code", "vendor.current")
            self.assertEqual(run.call_args.args[0][-2:], ["--uninstall-extension", "vendor.current"])
            for unknown in ("vendor.old", "--help"):
                with self.assertRaises(ValueError):
                    extension_catalog.manage("uninstall", "Visual Studio Code", unknown)
            self.assertEqual(run.call_count, 1)

    def test_project_skills_resolve_with_the_chat_agent_names(self):
        for agent, directory in [("Cursor Agent", ".cursor"), ("Gemini", ".gemini")]:
            skill = self.project / directory / "skills" / "audit" / "SKILL.md"
            skill.parent.mkdir(parents=True)
            skill.write_text("# Audit")
            row, = extension_catalog.catalog(agent, self.project)
            self.assertEqual(row["invocation"], "/audit")
            self.assertEqual(extension_catalog.resolve_extension(agent, self.project, row["id"])["path"], str(skill))

    def test_xcode_uses_installed_plugins_and_component_enabled_state(self):
        root = self.home / "Library/Developer/Xcode/CodingAssistant/AgentPlugins"
        self.save(root / "PluginsManifest.json",
                  {"plugins": [{"name": "Design", "folderName": "design", "enabled": False}]})
        self.save(root / "design/plugin.json",
                  {"skills": [{"name": "Audit", "relativePath": "audit", "enabled": True}]})
        skill = root / "design/audit/SKILL.md"
        skill.parent.mkdir()
        skill.write_text("# Audit")
        rows = extension_catalog.catalog("Xcode", self.project)
        self.assertEqual({row["kind"] for row in rows}, {"skill", "plugin"})
        self.assertTrue(all(not row["personalSkill"] and not row["enabled"] for row in rows))

    def test_personal_import_publishes_all_files_and_refuses_to_replace_other_installations(self):
        source = self.project / "review"
        source.mkdir()
        (source / "SKILL.md").write_text("---\nname: Relecture\n---\n")
        (source / "notes.md").write_text("Notes")
        extension_catalog.manage("import-skill", "Gemini CLI", str(source))
        row, = extension_catalog.catalog("Gemini CLI", self.project)
        self.assertEqual(row["name"], "Relecture")
        self.assertTrue(row["personalSkill"])
        path = Path(extension_catalog.manage("skill-file", "Gemini CLI", row["path"]))
        self.assertEqual((path.parent / "notes.md").read_text(), "Notes")
        (source / "notes.md").write_text("Autre version")
        with self.assertRaises(ValueError):
            extension_catalog.manage("import-skill", "Gemini CLI", str(source))
        self.assertEqual((path.parent / "notes.md").read_text(), "Notes")
        with self.assertRaises(ValueError):
            extension_catalog.manage("skill-file", "Cursor", str(path))

    def test_shared_links_and_project_skills_are_visible_and_protected(self):
        shared = self.project / ".cursor/skills/test"
        shared.mkdir(parents=True)
        (shared / "SKILL.md").write_text("# Test")
        root = self.home / ".cursor/skills"
        root.mkdir(parents=True)
        (root / "alias").symlink_to(shared)
        rows = extension_catalog.catalog("Cursor", self.project)
        self.assertEqual(len(rows), 2)
        for row in rows:
            self.assertFalse(row["personalSkill"])
            with self.assertRaises(ValueError):
                extension_catalog.manage("skill-file", "Cursor", row["path"])
        (shared / "link").symlink_to(shared / "SKILL.md")
        with self.assertRaises(ValueError):
            extension_catalog.manage("import-skill", "Cursor", str(shared))

    def test_install_vsix_passes_an_absolute_file_as_one_argument(self):
        file = self.project / "test extension.vsix"
        file.write_bytes(b"fixture")
        with patch("agents.extension_catalog.subprocess.run") as run:
            extension_catalog.manage("install-vsix", "Cursor", str(file))
            self.assertEqual(run.call_args.args[0][-2:], ["--install-extension", str(file)])
            with self.assertRaises(ValueError):
                extension_catalog.manage("install-vsix", "Cursor", "--other")
            self.assertEqual(run.call_count, 1)

    def test_agent_plugin_commands_are_user_scoped_and_do_not_approve_marketplace_commands(self):
        directory = self.home / "bin"
        directory.mkdir()
        selector = "fixture@local-test"
        log = self.home / "calls.jsonl"
        mock_cli = """import json, os, sys
from pathlib import Path
home = Path(os.environ["HOME"])
args = sys.argv[1:]
agent = Path(sys.argv[0]).name
assert Path.cwd() == home.resolve()
with (home / "calls.jsonl").open("a") as out:
    print(json.dumps([agent] + args), file=out)
if args == ["plugin", "list", "--json"]:
    plugin = "fixture@local-test"
    if agent == "claude":
        print(json.dumps([{"id": plugin, "scope": "user"}, {"id": "project@local-test", "scope": "project"}]))
    else:
        print(json.dumps({"installed": [{"pluginId": plugin, "installed": True}]}))
elif args[-1] == "requires-command@local-test":
    print(json.dumps({"shownCommand": {"sha256": "fixture"}}))
    sys.exit(1)
elif args[-1] == "missing@local-test":
    print(json.dumps({"message": "Marketplace introuvable"}))
    sys.exit(1)
else:
    print("{}")
"""
        for cli in ["claude", "codex"]:
            executable = directory / cli
            executable.write_text("#!" + sys.executable + "\n" + mock_cli)
            executable.chmod(0o700)
        with patch.dict(os.environ, {"PATH": str(directory), "HOME": str(self.home)}):
            for source in ["Claude Code", "Codex"]:
                extension_catalog.manage("install-plugin", source, selector)
                extension_catalog.manage("remove-plugin", source, selector)
                with self.assertRaisesRegex(ValueError, "installations de cet utilisateur|installed for this user"):
                    extension_catalog.manage("remove-plugin", source, "project@local-test")
                with self.assertRaisesRegex(ValueError, "Marketplace introuvable"):
                    extension_catalog.manage("install-plugin", source, "missing@local-test")
            with self.assertRaisesRegex(ValueError, "autorisation|permission"):
                extension_catalog.manage("install-plugin", "Claude Code", "requires-command@local-test")
            before = log.read_text()
            for invalid in ("--help", "plugin", "x@-m", "ok@market --yes", "file@../local", "p@m@extra"):
                with self.assertRaises(ValueError):
                    extension_catalog.manage("install-plugin", "Codex", invalid)
            self.assertEqual(log.read_text(), before)
        calls = [json.loads(line) for line in log.read_text().splitlines()]
        self.assertIn(["claude", "plugin", "install", "--scope", "user", "--json", selector], calls)
        self.assertIn(["claude", "plugin", "uninstall", "--keep-data", "--scope", "user", "--json", selector], calls)
        self.assertIn(["codex", "plugin", "add", "--json", selector], calls)
        self.assertIn(["codex", "plugin", "remove", "--json", selector], calls)
        self.assertFalse(any("--yes" in args or "--accept-command" in args or "-y" in args for args in calls))
        self.assertFalse(any(args[-1] == "project@local-test" for args in calls))
