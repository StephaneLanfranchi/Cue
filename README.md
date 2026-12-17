# Cue

Cue is a Mac app for working with several coding agents on the same project. Ask one agent to trace a bug, have another check the proposed fix and keep the discussion with the code it refers to.

**macOS 15+** · English and French · [MIT license](LICENSE)

## Try a conversation

Open a project folder in Cue. Choose an agent in the composer or type `@` to address one by name. With both Codex and Claude Code installed, try this as a single message.

> @Codex Find out why a search with no results leaves the old list on screen. Propose a fix without editing files.
>
> @Claude Wait for Codex, then review the proposed fix. Which test would catch this regression?

You can also split work across **Claude Code and Codex**. Give each agent an independent step in a shared plan, such as updating the search view and writing a test in a separate file. Start both steps, then review the proposed changes before applying them. A group message alone runs in sequence.

## Build and run

You’ll need Xcode, Python 3.11 or later and at least one signed-in command-line client. Cue uses the Python standard library. The clients handle their own authentication and billing.

| Client | Executable | Mention |
| --- | --- | --- |
| [Claude Code](https://code.claude.com/docs/en/legal-and-compliance) | `claude` | `@Claude` |
| Codex CLI | `codex` | `@Codex` |
| Gemini CLI | `gemini` | `@Gemini` |
| Cursor Agent | `cursor-agent` | `@Cursor` |

1. Install Python from [python.org](https://www.python.org/downloads/macos/) or Homebrew. Check the interpreter your terminal uses with `python3 --version`.
2. Run the client you want to use in Terminal and complete its sign-in.
3. Open [Cue.xcodeproj](Cue.xcodeproj), select **Cue → My Mac** and press **⌘R**. Cue creates its local databases on first launch.

<details>
<summary>Release build and command discovery</summary>

From the repository root, build and launch the app with Xcode’s command-line tools.

```sh
xcodebuild -project Cue.xcodeproj -scheme Cue -configuration Release \
    -destination "platform=macOS,arch=$(uname -m)" -derivedDataPath build build
open "build/Build/Products/Release/Cue.app"
```

Cue checks common installation directories and the app’s `PATH`. If a tool works in Terminal but Cue cannot find it, quit Cue and start the executable from that shell.

```sh
"build/Build/Products/Release/Cue.app/Contents/MacOS/Cue"
```

If the Python version check fails, put the directory containing Python 3.11 or later first on your shell’s `PATH` before running the tests or registering the peer tools.

</details>

## How Cue works

The Mac interface uses Swift, SwiftUI and AppKit. A Python relay routes messages to the installed clients. SQLite keeps conversations, tasks and plans on your Mac. Each client may send prompts and project context to its provider. Review the [client terms and notices](THIRD_PARTY_NOTICES.md) before using a project with sensitive data.

Cue follows your macOS language settings. Changing the app language leaves messages and project files in their original language.

<details>
<summary>Ask for a second opinion from Claude Code or Codex</summary>

The optional `cue-peer` server lets an external Claude Code or Codex session send a read-only request to the other agent and collect its reply through the Model Context Protocol (MCP).

Keep Cue.app at a stable path. The example uses the Release build above. Set the three variables, then run the registration command for each client you use.

```sh
cue_app="$PWD/build/Build/Products/Release/Cue.app"
cue_peer="$cue_app/Contents/Resources/Relay/peer_mail.py"
cue_python="$(python3 -Ic 'import sqlite3, sys, tomllib; assert sys.version_info >= (3, 11); print(sys.executable)')"
test -f "$cue_peer" && test -x "$cue_python" && claude mcp add --transport stdio --scope user cue-peer -- "$cue_python" -IB "$cue_peer" --agent claude
test -f "$cue_peer" && test -x "$cue_python" && codex mcp add cue-peer -- "$cue_python" -IB "$cue_peer" --agent codex
```

Start a new session and ask Claude Code to “use cue-peer to ask Codex to review this change and bring the reply back here.”

`send_peer_message` returns a ticket. Call `await_peer_reply` with that ticket and the same absolute project path. If the reply is pending, reuse the ticket after reconnecting. To restrict a server to one directory, append `--project "/absolute/path/to/project"` to its registration command. Update the registration if you move Cue.app.

</details>

<details>
<summary>Local data and migration</summary>

Cue stores relay data in `~/Library/Application Support/Cue/Relay/`. The mailbox database (`mailbox.sqlite3`) holds conversations and recipients. The runtime database (`runtime.sqlite3`) holds activity, questions and plans. JSON files keep conversation references and pending requests.

To move an earlier installation, let pending exchanges finish and quit Cue and the clients. Run the [migration script](Scripts/relocate_relay.py) before launching Cue at the new location. The destination directory must not already exist. Supply the actual source path.

```sh
python3 Scripts/relocate_relay.py "/path/to/previous/data" "$HOME/Library/Application Support/Cue/Relay"
```

</details>

<details>
<summary>Diagram previews</summary>

Cue draws Mermaid flowcharts, directed and undirected DOT graphs, and simple Mermaid and PlantUML sequence and class diagrams locally. Use Markdown fences named `mermaid`, `dot` / `graphviz`, or `plantuml` / `puml`. The original text is available below each preview. Advanced syntax such as Gantt charts, DOT subgraphs, UML inheritance and PlantUML macros is displayed as copyable source.

</details>

<details>
<summary>Optional Simulator video on Apple silicon</summary>

Interactive control uses RocketSim when available.

Xcode bundles whichever of the two optional components have been prepared in `Cue/Vendor/FBSimulatorVideo/`. To build for distribution without these components, use a fresh copy of the public sources. See the [distribution notices](THIRD_PARTY_NOTICES.md) for the applicable Apple terms.

1. For JPEG video, download `idb-companion.macos-arm64.tar.gz` from [Meta idb 1.7.8](https://github.com/meta/idb/releases/tag/v1.7.8). From the repository root, verify the archive and extract only `sim-video`. Adjust the download path as needed.

   ```sh
   archive="$HOME/Downloads/idb-companion.macos-arm64.tar.gz"
   printf '%s  %s\n' 44369a2df0b62e3a1764de61bd09280999c7e9b27ea8f20bff1ea3a9db0302a2 "$archive" |
     shasum -a 256 -c - &&
     tar -xzf "$archive" -C Cue/Vendor/FBSimulatorVideo ./sim-video
   ```

2. For native video through the XPC service, install XcodeGen, then download and extract the [idb revision used by Cue](https://github.com/meta/idb/archive/eaf0f0c4f44bcc9f95d3e3f651d663f7df5e0460.tar.gz). Run the [rebuild script](Cue/Vendor/FBSimulatorVideo/SurfaceService/build.sh) from the repository root.

   ```sh
   Cue/Vendor/FBSimulatorVideo/SurfaceService/build.sh \
     "$HOME/Downloads/idb-eaf0f0c4f44bcc9f95d3e3f651d663f7df5e0460"
   ```

</details>

## Tests

Run the following from the repository root in a graphical macOS session. The suite runs Python tests, builds Cue in a temporary directory and checks the Swift models, localization and rendering.

```sh
./Tests/run.sh
```

For the Python tests alone, use the same interpreter you checked during setup.

```sh
PYTHONPATH=Relay:Cue/Resources/Helpers python3 -B -m unittest discover -s Tests/Python
```

## Source guide

| Area | Where to start |
| --- | --- |
| Mac app | [Application](Cue/Application) manages windows and notifications. [Features](Cue/Features) contains the project workspace and conversations. |
| Interface | [DesignSystem](Cue/DesignSystem), [resources](Cue/Resources) and the [design guide](DESIGN.md) cover shared components, translations and [mockups](Documentation/Mockups). |
| Messages | [app_session.py](Relay/app_session.py) manages the relay. [mailbox_relay.py](Relay/mailbox_relay.py) routes requests. |
| Collaboration | [Discussions](Relay/discussions), [planning](Relay/planning) and [reviews](Relay/reviews) handle questions, assignments and findings. |
| Tests | [Python](Tests/Python) covers the relay and helpers. [Swift](Tests/Swift) covers the app. |

## License and redistribution

Cue’s original code is available under the [MIT license](LICENSE). The [third-party notices](THIRD_PARTY_NOTICES.md) identify bundled components, corresponding sources and terms for software installed separately by the user. When redistributing Cue.app, retain the licenses and notices included in `Contents/Resources`.
