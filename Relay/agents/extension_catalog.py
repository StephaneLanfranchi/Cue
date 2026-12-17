"""Installed extensions available to the two local command-line agents."""

import hashlib
import fnmatch
import json
import os
from pathlib import Path
import re
import shutil
import stat
import tempfile
import subprocess
import sys
import threading
import tomllib

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from localization import tr
from agents.catalog import BY_NAME


def entry(kind, name, path, scope, enabled, invocation="", description="", plugin=None):
    plugin = plugin or {}
    # Keep two identically named skills from different directories distinguishable.
    key = json.dumps([kind, name, str(path), plugin.get("pluginID", "")])
    return {
        "id": hashlib.sha256(key.encode()).hexdigest(),
        "kind": kind, "name": name, "path": str(path), "scope": scope,
        "enabled": bool(enabled), "invocation": invocation, "description": description or "",
        "pluginID": plugin.get("pluginID", ""), "marketplacePath": plugin.get("marketplacePath", ""),
        "mcpServers": plugin.get("mcpServers", []), "appIDs": plugin.get("appIDs", []),
    }


def metadata(path):
    if not path.is_file():
        return {}
    with path.open(encoding="utf-8") as file:
        return json.load(file)


def header(path):
    """Read the scalar fields used for Claude's skill and command menu."""
    with path.open(encoding="utf-8", errors="replace") as file:
        if file.readline().strip() != "---":
            return {}
        result = {}
        key = None
        for line in file:
            if line.strip() in ("---", "..."):
                break
            if line[:1].isspace():
                if key:
                    result[key] += " " + line.strip()
                continue
            key, sep, value = line.partition(":")
            if not sep or key not in ("name", "description", "user-invocable"):
                key = None
                continue
            value = value.strip()
            result[key] = "" if value in (">", "|", ">-", "|-") else value
        return {k: v.strip().strip("\"'") for k, v in result.items()}


def claude_files(root, kind, scope, enabled, namespace="", plugin=None):
    if not root.exists():
        return
    if root.is_file():
        paths = [root]
    elif kind == "skill":
        paths = [root / "SKILL.md"] if (root / "SKILL.md").is_file() else root.glob("*/SKILL.md")
    else:
        paths = root.rglob("*.md")
    for path in paths:
        if not path.is_file():
            continue
        info = header(path)
        if kind == "skill":
            name = info.get("name") or path.parent.name
        else:
            name = path.stem
        full_name = namespace + name
        callable_name = re.fullmatch(r"[\w.:-]+", full_name)
        invocable = enabled and callable_name and info.get("user-invocable", "").lower() != "false"
        yield entry(kind, full_name, path, scope, invocable, "/" + full_name,
                    info.get("description"), plugin)


def component_dirs(root, manifest, key):
    value = manifest.get(key, [])
    values = [value] if isinstance(value, str) else value
    # Claude loads the conventional location alongside additional manifest paths.
    return dict.fromkeys([root / key, *(root / v for v in values if isinstance(v, str))])


def claude_catalog(project):
    claude_home = Path(os.environ.get("CLAUDE_CONFIG_DIR", Path.home() / ".claude"))
    plugins = json.loads(subprocess.check_output(
        ["claude", "plugin", "list", "--json"], cwd=project, stderr=subprocess.DEVNULL, timeout=20))
    items = []
    # Project skills take precedence over personal skills with the same command name.
    directories = []
    for directory in (project, *project.parents):
        if directory == Path.home() or directory == directory.parent:
            break
        directories.append((directory / ".claude", "project"))
        if (directory / ".git").exists():
            break
    directories.append((claude_home, "user"))
    denied = []
    for directory, _ in directories:
        for filename in ("settings.json", "settings.local.json"):
            settings = metadata(directory / filename)
            denied.extend(settings.get("permissions", {}).get("deny", []))
    seen = set()
    for directory, scope in directories:
        for kind, key in (("skill", "skills"), ("command", "commands")):
            for item in claude_files(directory / key, kind, scope, True):
                if item["invocation"] not in seen:
                    items.append(item)
                    seen.add(item["invocation"])

    if "/code-review" not in seen:
        items.append(entry("command", "code-review", "claude:code-review", "system", True, "/code-review",
                           tr("Review a file or project changes with Claude Code’s built-in command.")))

    for plugin in plugins:
        scope = plugin["scope"]
        bound = plugin.get("projectPath")
        if bound and not project.is_relative_to(Path(bound)):
            continue
        root = Path(plugin["installPath"])
        manifest = metadata(root / ".claude-plugin/plugin.json")
        plugin_id = plugin["id"]
        name = manifest.get("name") or plugin_id.split("@")[0]
        settings = {"pluginID": plugin_id}
        enabled = plugin.get("enabled", False)
        items.append(entry("plugin", name, root, scope, enabled,
                           description=manifest.get("description"), plugin=settings))
        for kind, key in (("skill", "skills"), ("command", "commands")):
            for directory in component_dirs(root, manifest, key):
                items.extend(claude_files(directory, kind, scope, enabled, name + ":", settings))
    for item in items:
        for rule in denied:
            if rule == "Skill" or (rule.startswith("Skill(") and rule.endswith(")") and
                                   fnmatch.fnmatchcase(item["name"], rule[6:-1])):
                if item["kind"] != "plugin":
                    item["enabled"] = False
    return items


def codex_inventory(project):
    # Both methods are metadata-only. No thread or model turn is created.
    with subprocess.Popen(["codex", "app-server", "--stdio"], cwd=project,
                          stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
                          text=True, encoding="utf-8") as server:
        timer = threading.Timer(25, server.kill)
        timer.start()
        try:
            def send(message):
                server.stdin.write(json.dumps(message) + "\n")
                server.stdin.flush()

            def request(number, method, params):
                send({"id": number, "method": method, "params": params})
                for line in server.stdout:
                    response = json.loads(line)
                    if response.get("id") == number:
                        if "result" in response:
                            return response["result"]
                        break
                raise RuntimeError(tr("The Codex server could not read its catalog."))

            request(1, "initialize", {"clientInfo": {"name": "cue", "version": "1"},
                                      "capabilities": {"experimentalApi": True}})
            send({"method": "initialized"})
            args = {"cwds": [str(project)]}
            skills = request(2, "skills/list", args)["data"]
            plugins = request(3, "plugin/installed", args)["marketplaces"]
            return skills, plugins
        finally:
            timer.cancel()
            server.kill()


def component_config(root, manifest, key, default):
    value = manifest.get(key, default)
    if isinstance(value, str):
        file = (root / value).resolve()
        value = metadata(file) if file.is_relative_to(root.resolve()) else {}
    return value if isinstance(value, dict) else {}


def codex_skill_overrides(codex_home, project):
    overrides = {}
    configs = [codex_home / "config.toml"]
    configs += [directory / ".codex/config.toml" for directory in (*reversed(project.parents), project)
                if directory != Path.home()]
    for config in configs:
        if config.is_file():
            with config.open("rb") as file:
                settings = tomllib.load(file).get("skills", {})
            for row in settings.get("config", []):
                if "path" in row and "enabled" in row:
                    overrides[Path(row["path"]).expanduser().resolve()] = row["enabled"]
    return overrides


def codex_catalog(project):
    skills, marketplaces = codex_inventory(project)
    items, plugins = [], {}
    codex_home = Path(os.environ.get("CODEX_HOME", Path.home() / ".codex"))
    reported = {(skill.get("pluginId"), Path(skill["path"]).resolve())
                for group in skills for skill in group["skills"]}
    overrides = codex_skill_overrides(codex_home, project)
    for market in marketplaces:
        location = Path(market["path"]) if market.get("path") else None
        market_root = location.parents[2] if location and location.parent.name == "plugins" else None
        for plugin in market["plugins"]:
            if not plugin["installed"]:
                continue
            name, plugin_id = plugin["name"], plugin["id"]
            version = plugin.get("localVersion") or plugin.get("version")
            root = codex_home / "plugins/cache" / market["name"] / name / (version or "")
            source = plugin.get("source", {})
            if not (root / ".codex-plugin/plugin.json").is_file() and source.get("type") == "local":
                root = Path(source["path"])
            manifest = metadata(root / ".codex-plugin/plugin.json")
            if not manifest:
                package = metadata(root / "plugin.json")
                manifest = {**package, **package.get("extensions", {}).get("com.openai", {})}
            servers = component_config(root, manifest, "mcpServers", "./.mcp.json")
            apps = component_config(root, manifest, "apps", "./.app.json")
            fields = {"pluginID": plugin_id, "marketplacePath": str(market_root or ""),
                      "mcpServers": list(servers.get("mcpServers", servers)),
                      "appIDs": [app["id"] for app in apps.get("apps", apps).values()
                                 if isinstance(app, dict) and isinstance(app.get("id"), str)]}
            scope = "project" if market_root and market_root.is_relative_to(project) else "user"
            interface = plugin.get("interface") or {}
            item = entry("plugin", interface.get("displayName") or name, root, scope,
                         plugin["enabled"], "@" + name,
                         manifest.get("description") or interface.get("shortDescription"), fields)
            items.append(item)
            plugins[plugin_id] = item
            # The standalone CLI can omit remotely installed plugin skills from skills/list.
            for directory in component_dirs(root, manifest, "skills"):
                if not directory.resolve().is_relative_to(root.resolve()):
                    continue
                for path in directory.glob("*/SKILL.md"):
                    if (plugin_id, path.resolve()) in reported:
                        continue
                    info = header(path)
                    label = name + ":" + (info.get("name") or path.parent.name)
                    enabled = plugin["enabled"] and overrides.get(path.resolve(), True)
                    items.append(entry("skill", label, path, scope, enabled, "$" + label,
                                       info.get("description"), fields))
    for group in skills:
        for skill in group["skills"]:
            owner = plugins.get(skill.get("pluginId"))
            fields = owner or {"pluginID": skill.get("pluginId") or ""}
            enabled = skill["enabled"] and (owner is None or owner["enabled"])
            items.append(entry("skill", skill["name"], skill["path"], skill["scope"], enabled,
                               "$" + skill["name"], skill.get("description"), fields))
    return items


# Only default-profile editor registries describe installed packages. A package left
# on disk after an update or uninstall must not reappear in the catalogue.
EDITORS = {
    "Visual Studio Code": (".vscode", "/Applications/Visual Studio Code.app/Contents/Resources/app/bin/code"),
    "Cursor": (".cursor", "/Applications/Cursor.app/Contents/Resources/app/bin/cursor"),
}


def personal_skills(source):
    home = Path.home()
    roots = {
        "Claude Code": Path(os.environ.get("CLAUDE_CONFIG_DIR", home / ".claude")),
        "Codex": Path(os.environ.get("CODEX_HOME", home / ".codex")),
        "Cursor": home / ".cursor",
        "Gemini CLI": home / ".gemini",
    }
    return roots[source] / "skills" if source in roots else None


def personal_skill_file(source, path):
    root = personal_skills(source)
    path = Path(path)
    return bool(root and path.name == "SKILL.md" and path.parent.parent == root and
                not path.parent.name.startswith(".") and path.is_file() and
                path.resolve() == root.resolve() / path.parent.name / "SKILL.md")


def local_skills(root, scope, plugin=None, enabled=True):
    for path in root.glob("*/SKILL.md"):
        if path.is_file() and not path.parent.name.startswith("."):
            info = header(path)
            yield entry("skill", info.get("name") or path.parent.name, path, scope, enabled,
                        description=info.get("description"), plugin=plugin)


def editor_catalog(source, project):
    root = Path.home() / EDITORS[source][0] / "extensions"
    items = []
    for row in metadata(root / "extensions.json") or []:
        identifier = row["identifier"]["id"]
        folder = root / row["relativeLocation"]
        if folder.parent != root or not folder.is_dir():
            continue
        package = metadata(folder / "package.json")
        translations = metadata(folder / "package.nls.json")
        def label(key):
            value = package.get(key) or ""
            return translations.get(value[1:-1], "") if value.startswith("%") and value.endswith("%") else value
        items.append(entry("extension", label("displayName") or identifier, folder, "defaultProfile", True,
                           description=label("description"), plugin={"pluginID": identifier}))
    if source == "Cursor":
        items.extend(local_skills(personal_skills(source), "user"))
        items.extend(local_skills(project / ".cursor/skills", "project"))
        for manifest in (Path.home() / ".cursor/plugins/local").glob("*/.cursor-plugin/plugin.json"):
            info = metadata(manifest)
            folder = manifest.parent.parent
            plugin_id = info.get("name") or folder.name
            owner = {"pluginID": plugin_id}
            items.append(entry("plugin", plugin_id, folder, "user", True,
                               description=info.get("description"), plugin=owner))
            items.extend(local_skills(folder / "skills", "user", owner))
    return items


def gemini_catalog(project):
    items = []
    for root, scope in ((personal_skills("Gemini CLI").parent, "user"), (project / ".gemini", "project")):
        items.extend(local_skills(root / "skills", scope))
        for manifest in (root / "extensions").glob("*/gemini-extension.json"):
            info = metadata(manifest)
            name = info.get("name") or manifest.parent.name
            owner = {"pluginID": name}
            items.append(entry("plugin", name, manifest.parent, scope, True,
                               description=info.get("description"), plugin=owner))
            items.extend(local_skills(manifest.parent / "skills", scope, owner))
    return items


def xcode_catalog():
    assistant = Path.home() / "Library/Developer/Xcode/CodingAssistant"
    plugins = assistant / "AgentPlugins"
    items = []
    for record in metadata(plugins / "PluginsManifest.json").get("plugins", []):
        folder = plugins / record["folderName"]
        if folder.parent != plugins or not folder.is_dir():
            continue
        manifest = metadata(folder / "plugin.json")
        name = record["name"]
        enabled = record.get("enabled", True)
        owner = {"pluginID": name}
        items.append(entry("plugin", name, folder, "user", enabled,
                           description=manifest.get("description"), plugin=owner))
        for skill in manifest.get("skills", []):
            path = folder / skill["relativePath"] / "SKILL.md"
            if path.resolve().is_relative_to(folder.resolve()) and path.is_file():
                items.append(entry("skill", skill["name"], path, "user", enabled and skill.get("enabled", True),
                                   description=header(path).get("description"), plugin=owner))
    for directory, scope in (("ClaudeAgentConfig", "Claude Code"), ("codex", "Codex"), ("gemini/.gemini", "Gemini")):
        items.extend(local_skills(assistant / directory / "skills", scope))
    return items


def import_skill(source, path):
    incoming = Path(path)
    root = personal_skills(source)
    if not root or not incoming.is_absolute() or incoming.name.startswith(".") or not (incoming / "SKILL.md").is_file():
        raise ValueError(tr("Choose a skill folder containing SKILL.md."))
    if incoming.is_symlink() or root.resolve().is_relative_to(incoming.resolve()):
        raise ValueError(tr("Choose the source folder for the skill."))
    for child in incoming.rglob("*"):
        mode = child.lstat().st_mode
        if not (stat.S_ISDIR(mode) or stat.S_ISREG(mode)):
            raise ValueError(tr("This folder contains a link or special file. Import a self-contained copy."))
    destination = root / incoming.name
    if destination.exists() or destination.is_symlink():
        raise ValueError(tr("This skill folder already exists."))
    root.mkdir(exist_ok=True, parents=True)
    with tempfile.TemporaryDirectory(prefix=".cue-", dir=root) as staging:
        staged = Path(staging) / incoming.name
        shutil.copytree(incoming, staged)
        # macOS RENAME_EXCL publishes the complete directory without replacing a concurrent import.
        import ctypes
        rename = ctypes.CDLL(None, use_errno=True).renamex_np
        if rename(os.fsencode(staged), os.fsencode(destination), 4) != 0:
            error = ctypes.get_errno()
            raise OSError(error, os.strerror(error))


def manage_agent_plugin(action, source, selector):
    part = r"[A-Za-z0-9][A-Za-z0-9_.-]{0,127}"
    if not re.fullmatch(part + "@" + part, selector):
        raise ValueError(tr("Enter an identifier in plugin@marketplace format."))
    commands = {"Claude Code": "claude", "Codex": "codex"}
    if source not in commands:
        raise ValueError(tr("Choose Claude Code or Codex for this plugin."))
    cli = [commands[source], "plugin"]
    # Run from the user's home so a project cannot change this operation's scope.
    options = dict(cwd=Path.home(), stdin=subprocess.DEVNULL, capture_output=True, text=True)
    removing = action == "remove-plugin"
    if removing:
        result = subprocess.run(cli + ["list", "--json"], **options, timeout=30, check=True)
        inventory = json.loads(result.stdout)
        if source == "Claude Code":
            installed = any(row.get("id") == selector and row.get("scope") == "user" for row in inventory)
        else:
            installed = any(row.get("pluginId") == selector and row.get("installed")
                            for row in inventory["installed"])
        if not installed:
            raise ValueError(tr("This plugin is no longer installed for this user."))
    if source == "Claude Code":
        args = ["uninstall", "--keep-data"] if removing else ["install"]
        args += ["--scope", "user"]
    else:
        args = ["remove" if removing else "add"]
    result = subprocess.run(cli + args + ["--json", selector], **options, timeout=120)
    if result.returncode:
        # Never pass consent flags or execute a command reported by a marketplace.
        try:
            payload = json.loads(result.stdout)
        except ValueError:
            payload = {}
        if isinstance(payload, dict) and payload.get("shownCommand"):
            raise ValueError(tr("This marketplace requires permission to run a command. Continue in ") + source + ".")
        message = (payload.get("message") or payload.get("error")) if isinstance(payload, dict) else None
        detail = message if isinstance(message, str) else result.stderr.strip()
        detail = re.sub(r"\x1b\[[0-9;]*m", "", detail)
        raise ValueError(detail[:450] if detail else source + tr(" declined this operation."))
    return ""


def manage(action, source, value):
    if action in ("install-plugin", "remove-plugin"):
        return manage_agent_plugin(action, source, value)
    if action == "import-skill":
        import_skill(source, value)
        return ""
    if action == "skill-file" and personal_skill_file(source, value):
        return value
    if source not in EDITORS or action not in ("install-vsix", "uninstall"):
        raise ValueError(tr("This action is unavailable for this extension."))
    if action == "install-vsix":
        file = Path(value)
        if not file.is_absolute() or file.suffix.lower() != ".vsix" or not file.is_file():
            raise ValueError(tr("Choose a VSIX file."))
        option = "--install-extension"
    else:
        if not re.fullmatch(r"[a-zA-Z0-9_-]+[.][a-zA-Z0-9_.-]+", value) or not any(
                row["kind"] == "extension" and row["pluginID"].casefold() == value.casefold()
                for row in editor_catalog(source, Path.cwd())):
            raise ValueError(tr("This extension is no longer part of the default profile."))
        option = "--uninstall-extension"
    subprocess.run([EDITORS[source][1], option, value], cwd=Path.home(), stdin=subprocess.DEVNULL,
                   stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, check=True, timeout=120)
    return ""


def catalog(agent_name, project):
    if agent := BY_NAME.get(agent_name):
        agent_name = agent.source or agent.name
    project = Path(project)
    if not project.is_absolute() or not project.is_dir():
        raise ValueError(tr("The project folder is inaccessible."))
    if agent_name == "Claude Code":
        items = claude_catalog(project)
    elif agent_name == "Codex":
        items = codex_catalog(project)
    elif agent_name in EDITORS:
        items = editor_catalog(agent_name, project)
    elif agent_name == "Gemini CLI":
        items = gemini_catalog(project)
    elif agent_name == "Xcode":
        items = xcode_catalog()
    else:
        raise ValueError(tr("Unknown source."))
    for item in items:
        item["source"] = agent_name
        if agent_name in ("Cursor", "Gemini CLI") and item["kind"] == "skill" and re.fullmatch(r"[\w.:-]+", item["name"]):
            item["invocation"] = "/" + item["name"]
        item["personalSkill"] = (item["kind"] == "skill" and not item["pluginID"] and
                                 personal_skill_file(agent_name, item["path"]))
    return sorted({item["id"]: item for item in items}.values(),
                  key=lambda item: (item["name"].casefold(), item["kind"], item["scope"]))


def resolve_extension(agent_name, project, extension_id):
    for item in catalog(agent_name, project):
        if item["id"] == extension_id and item["enabled"] and item["invocation"]:
            return item
    raise ValueError(tr("This extension is no longer available to this agent in this project."))


if __name__ == "__main__":
    try:
        if sys.argv[1] == "--manage":
            result = manage(*sys.argv[2:])
        else:
            result = catalog(sys.argv[1], sys.argv[2])
        print(json.dumps(result, ensure_ascii=False))
    except (IndexError, OSError, ValueError, KeyError, RuntimeError, subprocess.SubprocessError) as error:
        # Management errors travel on stdout so the app drains a single pipe.
        if sys.argv[1:2] == ["--manage"]:
            if isinstance(error, subprocess.TimeoutExpired):
                message = tr("The operation timed out. Refresh the catalog to check its status.")
            else:
                message = str(error) if isinstance(error, (ValueError, OSError)) else tr("The application did not complete this operation.")
            print(json.dumps(message, ensure_ascii=False))
        sys.exit(1)
