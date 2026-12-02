# Cue

Cue is an independent, open-source macOS app for working with Claude Code, Codex, Gemini CLI and Cursor Agent. Each conversation belongs to a local project. A Python relay delivers messages and records activity in SQLite on your Mac.

## Build and run

1. Use macOS 15 or later and Xcode. The project has been built with Xcode 27.2. Open Xcode once to finish installing its tools.
2. Install Python 3.11 or later from [python.org](https://www.python.org/downloads/macos/) or run `brew install python` if you use Homebrew. The relay uses the Python standard library.
3. Download or clone the sources, open [Cue.xcodeproj](Cue.xcodeproj), choose the **Cue** scheme and **My Mac**, and press **⌘R**. Cue creates its databases in your account on first launch.
4. To start a conversation, install and sign in to at least one supported command-line client, then select a project folder in Cue. Claude Code is optional and subject to [Anthropic’s terms](https://code.claude.com/docs/en/legal-and-compliance). The interactive Simulator preview uses RocketSim when available.

To build and open a Release version from the repository root:

```sh
xcodebuild -project Cue.xcodeproj -scheme Cue -configuration Release \
    -destination "platform=macOS,arch=$(uname -m)" -derivedDataPath build build
open "build/Build/Products/Release/Cue.app"
```

Cue supports English and French. It follows your macOS language preferences. To use a different language for Cue, select it in **System Settings → General → Language & Region → Applications**, then reopen Cue. Messages and project content retain their original language.

### Python and command discovery

Cue can run from the build directory or Applications. It searches your `PATH` and the standard Homebrew and python.org installation directories for a compatible interpreter. If a client or Python is only on your shell’s path, start the app from that shell:

```sh
"build/Build/Products/Release/Cue.app/Contents/MacOS/Cue"
```

## Talk to another agent from Claude Code or Codex

Place Cue.app where you intend to keep it. In a terminal, set its path (the example uses the Release build above), then register the local `cue-peer` tool in each client you use. Open a new client session. If you move the app, update the registered paths.

```sh
cue_app="$PWD/build/Build/Products/Release/Cue.app"
cue_peer="$cue_app/Contents/Resources/Relay/peer_mail.py"
cue_python="$(python3 -Ic 'import sqlite3, sys, tomllib; assert sys.version_info >= (3, 11); print(sys.executable)')"
test -f "$cue_peer" && test -x "$cue_python" && claude mcp add --transport stdio --scope user cue-peer -- "$cue_python" -IB "$cue_peer" --agent claude
test -f "$cue_peer" && test -x "$cue_python" && codex mcp add cue-peer -- "$cue_python" -IB "$cue_peer" --agent codex
```

For example, ask Claude Code to “use cue-peer to ask Codex to review this change and bring the reply back here.” The client sends the absolute project path and request with `send_peer_message`, receives a ticket, then calls `await_peer_reply` in the same project. Work can continue after closing Cue or disconnecting the client. A later session of the same client can read the reply with that ticket. To restrict a server to one directory, append `--project "/path/to/project"` to its Python command.

## Data and migration

Cue stores local state in `~/Library/Application Support/Cue/Relay/`. The `mailbox.sqlite3` database holds conversations and recipients. The `runtime.sqlite3` database holds activity, questions and plans. JSON files keep conversation references and pending requests. The app and external tools share this directory. New databases use SQLite write-ahead logging.

To migrate data from an earlier version, first let pending exchanges finish and quit the clients. Run the following before launching Cue for the first time. The destination must not already exist. The script copies and checks the databases and requests.

```sh
python3 Scripts/relocate_relay.py "/path/to/previous/data" "$HOME/Library/Application Support/Cue/Relay"
```

## Diagrams

Cue draws Mermaid flowcharts, directed and undirected DOT graphs, and simple Mermaid and PlantUML sequence and class diagrams locally. Use Markdown fences named `mermaid`, `dot` / `graphviz`, or `plantuml` / `puml`. The original text is available below each preview. Advanced syntax such as Gantt charts, DOT subgraphs, UML inheritance and PlantUML macros is displayed as copyable source.

## Optional native Simulator video on Apple silicon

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

## Project layout

| Directory | Contents |
| --- | --- |
| [Cue/Application](Cue/Application) | App startup, windows, notifications and sleep prevention. |
| [Cue/Features](Cue/Features) | Swift features grouped by task, including the composer and message transcript under Discussions. |
| [Cue/DesignSystem](Cue/DesignSystem) | Adaptive colors, icons and shared components. |
| [Cue/Resources](Cue/Resources) | App assets, translations and Python helpers for second opinions, corrections and shared plans. |
| [Cue/Vendor](Cue/Vendor) | Simulator capture service source and notices. |
| [Relay](Relay) | Bundled Python relay. `app_session.py` manages its lifetime and `mailbox_relay.py` delivers messages. |
| [Tests](Tests) | Python relay and helper tests, Swift model and rendering tests. |
| [Documentation/Mockups](Documentation/Mockups) | Interactive design studies. The [design guide](DESIGN.md) identifies approved references. |

In the relay, [agents](Relay/agents) contains usage reports and the extension catalog, [discussions](Relay/discussions) handles inline questions, [planning](Relay/planning) manages step assignment and execution, and [reviews](Relay/reviews) handles review findings. Python modules use `snake_case`. Swift filenames identify the primary type or feature.

## Tests

With Xcode, Python 3.11 or later and a graphical macOS session, run the suite from the repository root. It builds Cue in Debug in a temporary directory, runs the Python tests and runs the Swift harnesses, including diagram rendering in both light and dark appearances.

```sh
./Tests/run.sh
```

To run only the Python tests:

```sh
PYTHONPATH=Relay:Cue/Resources/Helpers python3 -B -m unittest discover -s Tests/Python
```

## License and redistribution

Cue’s original code is available under the [MIT license](LICENSE). The [third-party notices](THIRD_PARTY_NOTICES.md) identify bundled components, corresponding sources and terms for software installed separately by the user. When redistributing Cue.app, retain the licenses and notices included in `Contents/Resources`.
