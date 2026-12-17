# Cue design guide

## References and intent

Cue is a macOS workspace for conversations with Claude Code and Codex. Readers should be able to read a reply, see who is working and identify decisions that need their attention. Cue’s identity uses a centered saffron C, warm graphite surfaces, ivory text and understated controls. In light appearance, the same roles use paper-colored surfaces and brown ink.

The two approved, implemented references are **Walkthrough** for reading results and **In the thread** for following work and making decisions. Use their SwiftUI components as the reference for spacing, hierarchy and behavior. HTML mockups illustrate proposed changes and allow visual comparisons. Their sample values belong to the prototypes.

| Purpose | Project reference |
|---|---|
| App icon | [Centered saffron C artwork](Cue/Resources/AppIconSource.png) |
| Read, select and mark as seen | [SwiftUI card](Cue/Features/Reviews/SkillReportView.swift) · [Walkthrough, third variant](Documentation/Mockups/Reviews.html?v=3) |
| Follow an agent and reply | [Thread summary](Documentation/Mockups/Thread-summary.html) · [SwiftUI implementation](Cue/Features/Discussions/Transcript/InlineActivity.swift) · [Per-agent status](Documentation/Mockups/Thread-status.html?v=3). The status strip starts collapsed. Clicking it reveals timestamped public steps. Questions remain visible in the thread. |
| Implemented screens | [Activity, Usage and Settings](Documentation/Mockups/Visual-design.html) |
| Implemented workspace | [Sidebar, Tools, Session and composer](Documentation/Mockups/Workspace.html) |

## Colors

SwiftUI views use the four named colors in the asset catalog and the adaptive roles in [ReviewColor](Cue/DesignSystem/CueAppearance.swift). Use the values below to reproduce them in mockups. When extending the palette to other screens, share the existing Swift definition.

| Role | Dark | Light | Use |
|---|---|---|---|
| ProjectSurface | #212121 | #FFFFFF | Project sidebar |
| DiscussionSurface | #181818 | #F7F7F7 | Reading background |
| SessionSurface | #1A1A1A | #F9F9F9 | Right panel, close to the reading background |
| ComposerSurface | #2B2B2B | #FCFCFC | Message field |
| composerEdge | #77766F | #908D85 | Message field at rest, at least 3:1 against both adjacent surfaces |
| panel / list | #232321 / #1E1E1C | #FAF9F6 / #F2F1ED | Card and inset list |
| selected / border | #36342E / #45443E | #E5E1D6 / #D5D1C8 | Persistent selection and dividers |
| text / body / muted | #F0EFE9 / #D1CEC6 / #B3B0A7 | #24231F / #45433D / #605D54 | Title, body text and metadata |
| saffron | #F5CF76 | #795607 | Pending question, active indicator and primary action |
| green | #9CB7A5 | #38694A | Successful step or completed result |
| claudeSeries / codexSeries | #D39C80 / #86ABA8 | #8A5035 / #366C68 | Agent labels, chart series and quota bars |
| button / buttonEdge | #302F2A / #555248 | #F0EEE8 / #ADA89A | Secondary actions and their outlines |
| code / codeInk / codeEdge | #191918 / #E5D8B8 / #8E7947 | #EEECE5 / #55452A / #947B40 | Monospaced excerpt and side rule |

Saffron draws attention to a place where the user can act. Reserve the solid fill for the primary action on each card. Use dark ink on the saffron fill in dark appearance and light ink on the brown saffron fill in light appearance. Give each state a label and a recognizable shape. Use system red for errors and destructive actions. Keep system focus blue and the unread-message dot consistent with their macOS meanings.

Text and icons on solid saffron use `onSaffron` (#24231F in dark appearance, #FAF9F6 in light). When the composer is empty, the send button uses the neutral secondary-action surface.

## Typography, icons and dimensions

- Use the macOS system font. Messages use its rounded design and generous reading line spacing. Tools, menus and forms use its standard design. Reserve monospace for code, short paths and timestamps. Use tabular figures in numeric columns.
- At standard size, a card title or question uses 21 pt semibold, a finding title 24 pt semibold, an explanation 14–15 pt, a control 13–14 pt and metadata 12 pt. Prefer semantic SwiftUI text styles and proportional metrics so controls remain usable with larger text.
- In replies, use 15 pt rounded text, 17 pt primary headings and 15 pt bold subheadings. Use 13 pt monospace for code, 12 pt for table cells and copy actions, and 11 pt for timestamps.
- Use the [bundled Tabler icons](Cue/Resources/Assets.xcassets) through [TablerIcon](Cue/DesignSystem/TablerIcon.swift). Aim for 14–16 pt in status indicators and rows and 17–18 pt in navigation. Each agent has its own icon: `messages` for Claude Code, `terminal-2` for Codex, `layers-intersect` for Gemini and `code` for Cursor Agent. Use `AgentIcon` or `AgentIdentityLabel` in SwiftUI and `menuIcon` in AppKit menus. Preserve status symbols and chart markers. Give every icon-only button an accessible name and a tooltip.
- Reading and decision cards use a 12 pt corner radius, a thin border, 20–23 pt horizontal padding and hairline dividers. Option groups and buttons use 6–7 pt corners. The composer uses 17 pt corners. Allow 16–24 pt between groups and 4–8 pt between a label and its explanation.
- Body text has a reading width of about 680 pt. In the thread can extend to 808 pt, and Walkthrough to 836 pt. Keep the title in the center column. In narrow windows, stack controls and preserve the wording of questions and actions.

## Interaction patterns

**Results.** Use Walkthrough for reviews with several findings. Select one finding at a time, show its actual excerpt, stop navigation at the first and last findings, and show reading progress. The user marks a finding as seen. The agent’s result determines whether it is fixed.

In Walkthrough, “Fix and request a review” acts on the selected finding. The proposal keeps the diff, the results of running the same test before and after the fix, and the other agent’s assessment. Explicit confirmation applies the reviewed version to the file. The read marker remains independent of this decision.

Pin the shared plan just above its thread’s composer. The collapsed summary shows one completed step, the current step and the next step from their recorded statuses. Clicking the header expands all steps. On each revision, animate the counter and status icons over 180 ms. With Reduce Motion, update them immediately. Session shows the plan version, the last agent and each step’s status. Updating a plan sends the current plan and instruction to the selected agent. When a step is assigned in the thread, show its owner in secondary text beside the step. The status continues to describe work progress. An explicit request for parallel work shows both assignments in the plan. The detail view shows each agent’s report and the diff for each file awaiting approval.

**Skill evidence.** Use [Dans le fil](Documentation/Mockups/Skill-usage.html?v=1) beneath the corresponding agent reply. Before publication, show the agent beside the skill on the request. The collapsed line distinguishes confirmed invocation, observed instruction reads and unconfirmed usage. Expand it for the evidence and turn history. Keep Walkthrough for structured code reviews.

**Decisions.** Use In the thread when an agent needs user input. Show the agent, observed steps, question, consequences of each option and a free-text answer. Enable sending after a valid selection. Address the answer to the agent that asked and show resumed work on the same request.

**States.** In progress shows the observed action and active agent. Waiting identifies the question or dependency. Completed uses a checkmark and label. Interrupted or failed offers an explanation and a resume action when available. Show missing data as unavailable. Reserve zero for a measured value. Use the names “Claude Code” and “Codex” in interface text.

Keep the [activity strip](Cue/Features/Discussions/Transcript/InlineActivity.swift) while a request is pending. Show queued and read-only states when the relay confirms them. Order recipients by delivery order, falling back to mention order. After the last reply, remove the strip. Offer the recorded steps beside each reply’s author only when there are steps to inspect.

**Composer.** Every conversation is shared. Address requests and questions directly to agents with @. Keep the agent picker available when there is no explicit recipient. Return sends the message. Shift-Return inserts a new line. With a suggestion highlighted, Return accepts the suggestion.

Highlight direct addresses in the editor. Keep agent names inside code, linked discussion titles and handoff instructions as text. A single recipient becomes the next draft’s default after a successful send. A group keeps the previous default. Model choices made via @ apply to the current message only. Name the recipients in the Send tooltip and its accessible label. Offer replacement beside an unavailable agent and allow removal from a group.

The [composer](Cue/Features/Discussions/Composer/ChatComposer.swift) grows from one to seven lines. In a new discussion, the @, / and # buttons append the shortcut to the draft and open the corresponding suggestions. Place context usage beside the model and keep Send alone on the right. Show the recipient count for a group. If sending is unconfirmed, preserve the draft and offer Retry beside the error. Reuse the submission identifier until the draft changes.

**Controls.** Make hover, keyboard focus, selection and disabled states visually distinct. Row actions revealed on hover must also be reachable by keyboard and context menu. Respond immediately to a press and respect Reduce Motion. Preserve macOS menus, shortcuts, system settings and window behavior.

**Tooltips.** Use [CueTooltip](Cue/DesignSystem/CueTooltip.swift) for hover help. Attach `cueTooltip` to the control with a localized description of its current action. Install `cueTooltips()` once at the root of each window, sheet or popover with hover help, outside clipped content. The first tooltip waits 180 ms. Moving to a neighboring control within 300 ms displays its help immediately. Keep keyboard and VoiceOver labels independent of hover.

Leave 4 pt between the control and its tooltip. Bridge gaps of up to 50 ms between controls. Resize and reposition a visible tooltip over 140 ms between neighbors, crossfading text over 80 ms. Reduce Motion makes the change immediate.

Archived discussions are in Settings → Discussions → Archived discussions. After archiving, restoring or confirming deletion, show a notification centered below the middle column’s header or the archive window’s header. Include the number of affected discussions and an Undo action. Slide it down over 200 ms and back up over 160 ms on expiry or undo. Hover and focus pause the timeout. Reduce Motion uses a 100 ms fade.

In the **By agent** summary, names and icons stay in place. A saffron arc rotates during work. Publishing a reply draws a green checkmark. A line animates for 540 ms from the last contributor to the agent starting the synthesis. Questions, waiting and interruptions have distinct symbols. With Reduce Motion, all symbols remain still.

In the transcript, place a visual after its paragraph, aligned with the text. Keep its original proportions and background. Limit preview height to 148 pt for images and 184 pt for diagrams with labels. Reveal the enlarge action on hover or focus. Clicking opens a sheet. Escape returns to the message. SVG source is available from the sheet or context menu. Cue draws supported flowcharts, directed and undirected graphs, sequences and simple class diagrams locally from Mermaid, PlantUML and DOT blocks. The Source command names the format and expands the original text below the diagram, with a Copy code action. Advanced syntax and diagrams that are illegible at the available size appear directly as source code.

## Motion and density

Use the shared row and panel dimensions in `CueMetrics`. Consecutive replies from one agent to the same request within the same clock minute can share a header. Keep headers for recorded steps, delayed replies, references and peer exchanges. Preserve the author in the accessibility label for each reply.

Indent discussions under their projects. Show both ends of a long title when searching or navigating with the keyboard. Use the hand icon for unanswered questions and the clock for pending work. The Activity count covers unanswered questions in visible, unarchived discussions of the selected project, independent of the search filter.

Leave 8 pt between message rows and add 14 pt before a new user turn. Preserve the visible passage when an earlier status strip disappears. At the end of the thread, fade in the newest message over 160 ms with 5 pt of upward travel for a sent message and 2 pt for a reply. Skip this transition for existing messages, while reading earlier replies and with Reduce Motion.

Session opens from its button, fading in and scaling from 98.5% to 100% over 160 ms. It closes in 100 ms. Marking a finding as seen animates the counter over 160 ms. Reduce Motion makes these changes immediate. Typing, suggestions, periodic updates and the simulator surface respond directly.

The first message each day shows the date. Later messages show the time. The full date remains available on hover and through VoiceOver. Session shows cited files and repository status when content or an error is available.

Hovering over a command immediately gives its hit area a neutral background. A warm background and slightly heavier title identify the open discussion in the sidebar. In multiple selection, each chosen discussion has a small checkmark at the trailing edge. The extensions catalog opens in one click. Filter by source and use @ in the composer to choose recipients. In the Session panel, the Discussion section includes a Caffeine Mode switch showing the saved preference for the open thread. Keeping the Mac awake follows actual work in that thread.

In Activity, each agent’s action label in a group request crossfades over 140 ms when its status changes. Reduce Motion disables this fade.

**Proposed experiment.** For a two-agent request, move the active indicator to the agent starting work. Only an observed phase change would trigger the movement. Labels, checkmarks and the action description would remain readable at rest. [Try the agent handoff mockup](Documentation/Mockups/Agent-handoff.html).

## Screen guidance

| Surface | Design decision |
|---|---|
| Transcript, composer and commands | Keep Walkthrough and In the thread, the / and @ suggestions, and the recipient and model controls in the composer. Show the recipient count for group messages. The ring indicates discussion context usage when a measurement is available. Its associated window explains account limits. |
| Sidebar and header | Keep the project and recent-discussion groups, open/closed folder icons and fixed commands. Align project and discussion rows to the same margin and give them the same hover and selection backgrounds. In a project row, the folder toggles its discussions and the title selects the project. Fade long titles at the edge when idle. On discussion hover or keyboard selection, show 14 pt Tabler Pin (or Unpin) and Archive buttons with 24 pt hit areas. Each acts on its own discussion. Project rows keep their ellipsis menu. Sidebar context menu icons are 14 pt. Keep actions available in the context menu. Use a continuous 5 pt radius for the selected background. Keep read, pinned and pending-task indicators visible. |
| Session, tools and simulator | Keep the floating Session panel and tabbed tools. Center the six tools in their picker. Anchor the Session card below its button and scope its tasks to the discussion. Preserve the simulator image’s colors and frame rate. |
| Activity | Use the In the thread surfaces for areas that currently mix system accent and quaternary fills. A request to @ensemble forms one group. Align the active agent, current action and expandable history. |
| Usage | Keep layout A, its four periods and the selected day. Distinguish account limits from project token usage. Use terracotta for Claude Code and teal for Codex, with patterns and a legend. Highlight the selected day in saffron. |
| Settings | Follow [mockup A, Sections](Documentation/Mockups/Settings.html). Open to Agents and models, with macOS pickers and access to Usage. General contains appearance (Auto, Light, Dark), Caffeine and notifications. Discussions provides access to archives. In a narrow window, move sidebar navigation above the content. |

## Checks before shipping

1. Identify the SwiftUI reference component and explain any necessary differences.
2. Compare a screenshot of the build with the approved mockup using realistic content in dark and light appearances. Check a narrow window and long text.
3. Check tab order, visible focus, VoiceOver names, and active, disabled and empty states. Selection and errors must remain identifiable in grayscale.
4. When a visual decision is approved, update this guide and its visual reference together. An evolving mockup becomes a reference after approval.

## Cross-thread references

Typing “#” or “the discussion” in the composer suggests matching titles and messages. Selecting a result opens a local preview. “Link only” sends its title. “Passage” sends editable text. “Entire discussion” sends the messages shown in the preview. For a reference in the same project, select the entire conversation by default or an editable excerpt for long threads. Outside the project, start with the link only. The attached reference retains this snapshot. Its title remains clickable in the thread. “Request a reply” addresses a question to the selected thread, using that thread’s context and agent. Several threads can answer the same request. Each reply stays attached to its source. Before synthesizing, the agent can ask each consulted thread for clarification. The follow-up question and answer appear in both discussions.

“Live” follows up to three conversations in the same project for the current request. Show the initial excerpt and explain that each active agent can receive up to three short updates across all sources. Following a conversation does not request a reply from it.

## Agent picker

Typing @ opens [Search](Documentation/Mockups/Agent-mentions.html), a list filterable by agent and model. The selection applies to the message being drafted. A second mention adds a recipient. Insert the mention as a [segmented label](Documentation/Mockups/Inline-mentions.html) at the cursor and retain that appearance in the transcript. The tinted segment contains the agent’s Tabler icon, and the text uses its short name. Copy and paste preserve the @ address. The response starts with the same icon and the full name in bold. Deleting a mention removes that recipient. Put shared instructions before the mentions. Instructions after a mention belong to that agent. Adjacent mentions share the instruction that follows.

Use [the inline skill reference](Documentation/Mockups/Skill-invocation.html) for every agent. Preserve the editable slash and skill name in place from the composer to the sent message. Tint the name and its rounded outline with the recipient’s color. The relay resolves the chosen skill against that agent’s own catalog.

## Installed agents and discussion models

Settings and the composer read the same catalog. Cue detects the Claude Code, Codex, Gemini and Cursor Agent commands at startup and monitors their availability in the background. Model lists come from the CLI or its local distribution. An installed command may still require account sign-in. “Default” lets the CLI choose the model. “Use Cue settings” restores the configured model for this agent in this discussion. A mention addresses the named agent. An instruction such as “@Codex ask @Claude to check batch B” assigns the request to Codex. Its message to Claude, Claude’s reply and Codex’s answer stay in the same thread. Earlier @ensemble consultations remain readable.

The approved [Library mockup](Documentation/Mockups/Extension-library.html) covers skills and plugins. The row background indicates the selection in the catalog. Keep the window title centered and show installation scope in the detail view.

Installed Extensions shows the source and scope of each installation. Removing an item affects the selected installation and requires confirmation. Session in the right panel follows the open thread. The Tasks tool identifies the project and distinguishes active tasks from completed work.

Local images and standalone SVG diagrams appear as previews in the thread. Replies and files stay associated with the discussion that produced them.

Use the approved [right-aligned bubble](Documentation/Mockups/User-messages.html#bubble) for outgoing user messages. Size the bubble to its content up to 90% of the reading column. Use the adaptive button surface, 15 pt corners and a tighter 4 pt lower trailing corner. Omit the visible author label. Reveal the timestamp and adjacent copy icon together below the bubble on hover or keyboard focus. Reserve space for this row and keep it visible while the pointer moves onto the copy button. VoiceOver has access to the author and full date. Agent replies show the author and timestamp in their header and omit the message copy button.

Under a code block, Copy code preserves indentation. The copy icon below an outgoing bubble copies its full Markdown. The selection popover offers Copy for the highlighted passage. “Copied” replaces the action label to confirm.

## macOS notifications

The [notification mockup](Documentation/Mockups/Notifications.html) is approved. A blocking question names the agent, as in “Codex is waiting for your choice.” A result addressed to the user names its author, as in “Reply from Claude Code.” The body identifies the project and discussion. macOS manages the native banner, sound and preview privacy.

Internal exchanges and contributions to an upcoming synthesis remain in the thread. A question keeps its identity across handoffs. When the relevant passage is already visible in the active window, its appearance in the thread is sufficient. Clicking a notification opens the matching message or question, including an answer already given. Archives open read-only. Cue explains when a deleted or hidden passage is unavailable.
