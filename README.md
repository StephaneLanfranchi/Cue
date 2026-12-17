# Cue

Cue is a Mac app for working with several coding agents on the same project. Ask one agent to trace a bug, have another check the proposed fix and keep the discussion with the code it refers to.

**macOS 15+** · English and French · [MIT license](LICENSE)

<a href="Documentation/Captures/Cue/cue-conversation.webp"><img src="Documentation/Captures/Cue/cue-conversation.webp" width="100%" alt="Claude Code and Codex discussing the elevation chart for the Lac Blanc loop in the same Cue conversation."></a>

*Claude Code draws a trail’s elevation profile and Codex checks the labels for an iPhone screen. All screenshots use sample data.*

<details>
<summary>Explore six more screenshots</summary>

**Plan a release with Claude Code, Codex and Gemini**

<a href="Documentation/Captures/Cue/cue-shared-plan.webp"><img src="Documentation/Captures/Cue/cue-shared-plan.webp" width="100%" alt="A shared release plan with two of four checks complete and tasks assigned to Claude Code, Codex and Gemini."></a>

**Follow background tasks across a project**

<a href="Documentation/Captures/Cue/cue-project-tasks.webp"><img src="Documentation/Captures/Cue/cue-project-tasks.webp" width="100%" alt="Cue’s project panel lists three running tasks and one question about importing GPX files."></a>

**Answer a question about duplicate trails**

<a href="Documentation/Captures/Cue/cue-inline-question.webp"><img src="Documentation/Captures/Cue/cue-inline-question.webp" width="100%" alt="Claude Code offers three ways to handle duplicate trails and a field for another reply."></a>

**Read the source file alongside an explanation**

<a href="Documentation/Captures/Cue/cue-workspace.webp"><img src="Documentation/Captures/Cue/cue-workspace.webp" width="100%" alt="Codex explains offline access beside the open TrailStore.swift file."></a>

**Review findings and request a fix**

<a href="Documentation/Captures/Cue/cue-code-review.webp"><img src="Documentation/Captures/Cue/cue-code-review.webp" width="100%" alt="Codex flags three issues in the offline map cache, including a failed update that could erase a saved map."></a>

**Compare project usage and account limits**

<a href="Documentation/Captures/Cue/cue-usage.webp"><img src="Documentation/Captures/Cue/cue-usage.webp" width="100%" alt="A daily usage chart for Claude Code and Codex with account limits and project totals."></a>

</details>

## Try a conversation

Open a project folder in Cue. Choose an agent in the composer or type `@` to address one by name. With both Codex and Claude Code installed, try this as a single message.

> @Codex Find out why a search with no results leaves the old list on screen. Propose a fix without editing files.
>
> @Claude Wait for Codex, then review the proposed fix. Which test would catch this regression?

You can also split work across agents invited to the conversation. Give each agent an independent step in a shared plan, such as updating the search view and writing a test in a separate file. Start both steps, then review the proposed changes before applying them. A group message alone runs in sequence.

Type `#` to reference another conversation. Within the same project the preview selects the conversation by default, or an editable excerpt for long threads. Other projects and unassigned conversations default to a title only. Check the preview and recipients before attaching. These options share a snapshot. Follow-up turns can use up to 12,000 characters of earlier snapshots, starting with the most recent.

Choose **Live** to follow up to three other conversations in this project for the current request. Each addressed agent gets a preview of up to 1 KiB per source. While it works, Cue checks locally for new public messages about once a second. It keeps the latest two per source and groups bursts at least five seconds apart. Private group instructions, peer traffic and nested attachments stay out of the feed. A reference supplies context only and grants no permissions.

Each agent run gets at most three batches of up to 1,600 bytes each across all sources, plus delivery instructions. These use model context and may count toward usage. Cue uses the active session or the next available progress checkpoint. It never wakes an idle agent or requests a separate review for a live reference alone. Check activity for delivery and receipt. Late updates can be missed. Attach the reference again to follow it in a later request.

Cue allows one editing turn per project. A direct coding request from another thread waits automatically. Another agent in the same thread can still reply in read-only mode. Applying a proposed file while the project is busy requires a retry. If the file changed, Cue rejects the outdated proposal and releases its outstanding reservations. Ask for a new proposal based on the current files. Already applied files remain in place.

## Build and run

You’ll need Xcode, Python 3.11 or later and at least one signed-in command-line client. Cue uses the Python standard library. The clients handle their own authentication and billing.

| Client | Executable | Mention |
| --- | --- | --- |
| [Claude Code](https://code.claude.com/docs/en/legal-and-compliance) | `claude` | `@Claude` |
| Codex CLI | `codex` | `@Codex` |
| Gemini CLI | `gemini` | `@Gemini` |
| Cursor Agent | `cursor-agent` | `@Cursor` |
| OpenCode | `opencode` | `@OpenCode` |
| Grok and DeepSeek through OpenCode | `opencode` | `@Grok`, `@DeepSeek` |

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
<summary>Shared discussions and delivery guarantees</summary>

Each new message in Cue is part of the shared thread. Choose an agent in the composer or address one with `@`. Only recipients start a model turn. Each turn starts with recent messages, assignments and decisions. Cue shares up to 24 messages of 4,000 characters each. Separate threads, previous private conversations and external client tickets stay outside that history.

While a client works, Cue monitors the same thread for new messages, questions and decisions roughly every 250 ms. It sends changes automatically to Claude Code via streaming input and to the active Codex turn via `turn/steer`. Agents can adjust upcoming steps without reading the thread. An operation already running can finish before the model acts on a correction. Idle agents receive context on their next turn.

In a read-only Codex session, Cue can hold a live reference detected between commands for up to three seconds. It sends the update as soon as the next command or response starts, or when the wait expires. This reduces interrupted model calls and repeated processing of the same context. Messages in the active conversation and turns with editing access bypass this delay.

Cue can ask Claude Code to interrupt a draft once per assignment for a live reference or a user message addressed to Claude. The same session continues with the update. Cue uses normal delivery while a tool or background task is running, while a previous update awaits confirmation, or once Claude has submitted a structured response. The activity log distinguishes sending an update from confirmed receipt. Usage includes both the interrupted draft and the corrected answer.

Gemini CLI, Cursor Agent and OpenCode use one Agent Client Protocol (ACP v1) session per active assignment. When a client advertises [session steering](https://github.com/agentclientprotocol/codex-acp/blob/main/docs/steering.md), Cue immediately sends new guidance to the running prompt. Only an explicit `injected` reply confirms delivery.

Otherwise, Cue offers Gemini and Cursor a session-local MCP tool called `cue_report_progress`. When the model reports progress between operations, the tool returns pending guidance within the current prompt. Cue stages the update in a private temporary directory and clears it on confirmed receipt or session cleanup. The agent can skip the tool. If the update remains unconfirmed, Cue sends it after the step in the same session. A correction never interrupts an active tool. Continuations can use extra quota, with a limit of 16 prompts and 240 seconds per assignment.

Use signed-in versions supporting `gemini --experimental-acp` or `cursor-agent acp`. For more models, install [OpenCode](https://opencode.ai/docs/cli/acp), [connect a provider](https://opencode.ai/docs/cli/providers) and refresh the agent list in Cue. The relay uses `opencode models --standalone` for discovery. These clients receive read-only instructions. Cue uses Cursor Ask and [OpenCode Plan](https://opencode.ai/docs/agents/). The only ACP permission Cue can grant is a single call to its own session-specific progress tool. Local client permissions still apply.

* `@Grok` and `@DeepSeek` appear when OpenCode lists matching models. Choose a provider and model in Cue to pin the destination. Automatic selection keeps a matching current model, then prefers a matching free model, then the first match. If no match is available at delivery, Cue reports the problem before sending the prompt.
* `@OpenCode` offers the remaining models as well. Choose a model before sharing project context with a new provider.

Expand a task to see new messages and confirmed delivery. Acknowledgment means the client accepted the input. If confirmation is missing when the main answer finishes, Cue saves the draft and requests one read-only check before publishing. A failed check retries from the saved draft.

</details>

<details>
<summary>Shared tasks and recovery</summary>

Invite the agents you want to work with in the same discussion. For example, ask “Create a shared checklist for reviewing the importer. Split the parser, accessibility and test reviews among the team. Run the independent checks and leave the final report pending.” To plan without starting work, say “Only prepare the checklist.”

Cue supports up to 30 uniquely titled steps per discussion. All seven catalog agents can read, extend and assign the plan in chat. Claude Code and Codex use MCP tools. The other clients use a session-specific structured reply in ACP. Check the saved plan in the discussion footer or Session panel. A model can describe a task without actually saving it.

Automatic distribution considers agents invited by the user in this thread. It preserves existing assignments and balances unassigned work by outstanding task count. Each agent handles one step per batch at a time. Additional steps wait for the next batch. Background work uses the provider’s quota. Workers receive discussion updates, step status and short result summaries through the same live channels as chat. A client may apply a correction at its next opportunity.

Concurrent edits require the current plan revision. The editor uses step numbers from that revision to preserve assignments across renames and moves. Duplicate detection ignores case, repeated whitespace and equivalent Unicode spellings. “Résumé” and “Resume” remain distinct. Active tasks retain their original title and owner.

If a message arrives too late for confirmed delivery, Cue asks the worker to check its draft in read-only mode, up to twice. Reopening Cue automatically requeues an interrupted background step once. These checks can use additional model quota. Pending file proposals still require approval. Cue rejects overlapping writes and returns failed tasks to the checklist for review.

</details>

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

### Optional checks with signed-in agents

These checks use real model quota in temporary projects.

* `python3 -B Tests/live_project_writes.py` checks a referenced decision, consecutive Codex and Claude Code edits in separate threads and a new proposal after an external change.
* `python3 -B Tests/live_handoff.py` checks references with matching titles, editing during a pending approval and recovery after a completed edit loses its draft.
* `python3 -B Tests/live_discussion.py claude codex` checks live corrections. Substitute `gemini cursor` to check those clients.
* `python3 -B Tests/live_discussion.py --reference codex` checks whether a running agent uses a new filename from a linked conversation in a single session. The source reply is staged locally.
* `python3 -B Tests/live_plan.py` checks shared tasks with Claude Code, Codex and DeepSeek through OpenCode.
* `python3 -B Tests/live_recovery.py` checks interrupted steps and a late correction with Claude Code and Codex.
* `python3 -B Tests/live_claude_literals.py` checks literal notation in code blocks.

## Source guide

| Area | Where to start |
| --- | --- |
| Mac app | [Application](Cue/Application) manages windows and notifications. [Features](Cue/Features) contains the project workspace and conversations. |
| Interface | [DesignSystem](Cue/DesignSystem), [resources](Cue/Resources) and the [design guide](DESIGN.md) cover shared components, translations and [mockups](Documentation/Mockups). |
| Messages | [app_session.py](Relay/app_session.py) manages the relay. [mailbox_relay.py](Relay/mailbox_relay.py) routes requests. |
| Collaboration | [Discussions](Relay/discussions), [planning](Relay/planning) and [reviews](Relay/reviews) handle questions, assignments and findings. |
| Tests | [Python](Tests/Python) covers the relay and helpers. [Swift](Tests/Swift) covers the app. |

<details>
<summary>Adding an agent</summary>

Start in [the agent catalog](Relay/agents/catalog.py). It supplies the relay and the generated [Swift enum](Cue/Features/Discussions/Agent.swift). No generator runs at app startup or during an Xcode build.

1. Append an entry. Preserve existing names, mentions, programs, order and single-digit topic codes. They identify saved settings, messages and recipients. Choose an unused code, an existing Tabler asset and an adaptive color from [CueAppearance](Cue/DesignSystem/CueAppearance.swift). Leave the skill source empty unless the provider supports [extension discovery](Relay/agents/extension_catalog.py).
2. For a read-only command that accepts standard input, an optional `--model` and newline-delimited JSON events, register its flags and reply decoder in [direct.py](Relay/agents/direct.py). The shared runner expects a final `result` event. Use the optional observer for text fragments or tool progress. A different protocol needs explicit handling in [runtime_events.py](Relay/runtime_events.py). Project edits, shared plans and peer tools require separate support.
3. Optionally add model discovery in [agent_models](Relay/agents/account_status.py). Without a list, the command selects its own model. Run `python3 -B Scripts/generate_agents.py` and include the generated Swift file with your changes.
4. Add a fake CLI test following [the direct provider tests](Tests/Python/test_direct_providers.py). Run the suite above. Check detection, removal, missing sign-in, model selection, mentions, and an existing group conversation after restart. See [DESIGN.md](DESIGN.md) for visual checks.

</details>

## License and redistribution

Cue’s original code is available under the [MIT license](LICENSE). The [third-party notices](THIRD_PARTY_NOTICES.md) identify bundled components, corresponding sources and terms for software installed separately by the user. When redistributing Cue.app, retain the licenses and notices included in `Contents/Resources`.
