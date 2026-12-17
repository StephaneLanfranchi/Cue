import SwiftUI

@MainActor @Observable final class ModelChoices {
    static let shared = ModelChoices()
    private let file = LocalMail.relay.appending(path: "models.json")
    private(set) var options: [Agent: [ModelOption]] = [:]
    private(set) var issues: [Agent: String] = [:]
    private(set) var scanning = true
    private var scanInProgress = false
    private var executables: [Agent: String]?
    private(set) var values: [String: String]
    var installed: [Agent] { Agent.allCases.filter { options[$0] != nil } }

    private init() {
        values = (try? JSONDecoder().decode([String: String].self, from: Data(contentsOf: file))) ?? [:]
    }

    private struct Catalog: Decodable, Sendable {
        let installed: Bool
        let models: [ModelOption]
        let issue: String?
    }

    func refreshIfNeeded(searchPath: String = LocalMail.executablePath, force: Bool = false) async {
        guard !scanInProgress else { return }
        scanInProgress = true
        defer { scanInProgress = false }
        let binaries = await Task.detached(priority: .utility) {
            var found: [Agent: String] = [:]
            for agent in Agent.allCases {
                for directory in searchPath.components(separatedBy: ":") {
                    let path = URL(filePath: directory).appending(path: agent.command).path
                    if FileManager.default.isExecutableFile(atPath: path) {
                        found[agent] = path
                        break
                    }
                }
            }
            return found
        }.value
        guard force || executables != binaries else { return }
        scanning = true
        defer { scanning = false }
        executables = binaries
        let automatic = ModelOption(id: "", title: String(localized: "Let the agent choose"))
        options = options.filter { binaries[$0.key] != nil }
        issues = [:]
        for agent in binaries.keys where options[agent] == nil && agent.command != Agent.opencode.command {
            options[agent] = [automatic]
        }
        await withTaskGroup(of: ([Agent], [String: Catalog]?).self) { group in
            for (command, agents) in Dictionary(grouping: binaries.keys, by: \.command) {
                group.addTask(priority: .utility) {
                    let catalogs = try? await LocalMail.report([String: Catalog].self,
                        arguments: ["--agent-catalogs", command], searchPath: searchPath)
                    return (agents, catalogs)
                }
            }
            for await (agents, catalogs) in group {
                for agent in agents {
                    if let catalog = catalogs?[agent.rawValue] {
                        options[agent] = catalog.installed ? [automatic] + catalog.models : nil
                        issues[agent] = catalog.issue
                    } else {
                        issues[agent] = String(localized: "The model list is unavailable.")
                    }
                }
            }
        }
    }

    func automaticTitles(in directory: String) async -> [Agent: String] {
        struct DefaultModel: Decodable { let model: String? }
        var titles: [Agent: String] = [:]
        for agent in installed where Agent.collaborators.contains(agent) {
            let report = try? await LocalMail.report(DefaultModel.self,
                arguments: ["--default-model", agent.rawValue, directory])
            guard !Task.isCancelled else { break }
            if let id = report?.model, !id.isEmpty {
                titles[agent] = options[agent]?.first { $0.id == id }?.title ?? id
            }
        }
        return titles
    }

    func set(_ model: String, for agent: Agent) throws {
        var updated = values
        updated[agent.rawValue] = model
        try JSONEncoder().encode(updated).write(to: file, options: .atomic)
        values = updated
    }
}

struct ModelSelector: View {
    let agent: Agent
    let choices: ModelChoices
    let onError: (String?) -> Void
    var body: some View {
        let options = choices.options[agent] ?? []
        let currentID = choices.values[agent.rawValue] ?? ""
        let currentTitle = options.first { $0.id == currentID }?.title ?? currentID
        Picker(agent.rawValue, selection: Binding(get: { choices.values[agent.rawValue] ?? "" }, set: { id in
            do {
                try choices.set(id, for: agent)
                onError(nil)
            } catch { onError(error.localizedDescription) }
        })) {
            ForEach(options) { option in
                Text(option.title).tag(option.id)
            }
            if !options.contains(where: { $0.id == currentID }) {
                Text(verbatim: currentID).tag(currentID)
            }
        }
        .accessibilityLabel(String(localized: "Model for \(agent.rawValue)"))
        .cueTooltip(currentTitle)
    }
}

struct AddressedDraft: Codable {
    var text = ""
    var agent: Agent = .claude
    var extensions: [Agent: MailExtension] = [:]
    var references: [DiscussionReference]?

    /// Choices made with @ apply only to this message. Older saved drafts have no choices.
    var mentionModels: [Agent: String]?
    var recipients: [Agent] {
        let addressed = explicitRecipients
        return addressed.isEmpty ? [agent] : addressed
    }

    func models(over defaults: [String: String]) -> [String: String] {
        guard let mentionModels, !mentionModels.isEmpty else { return defaults }
        var result = defaults
        for agent in explicitRecipients {
            if let model = mentionModels[agent] { result[agent.rawValue] = model }
        }
        return result
    }

    mutating func editText(_ value: String) {
        if !extensions.isEmpty {
            let before = ComposerToken.tokens(in: text)
            let after = ComposerToken.tokens(in: value)
            extensions = extensions.filter { _, item in
                item.kind == "plugin" || !before.contains { $0.matchesSkill(item.name) } || after.contains { $0.matchesSkill(item.name) }
            }
        }
        text = value
        if let models = mentionModels {
            let recipients = explicitRecipients
            let retained = models.filter { recipients.contains($0.key) }
            mentionModels = retained.isEmpty ? nil : retained
        }
    }

    mutating func attach(_ item: MailExtension, to agent: Agent) {
        if let previous = extensions[agent], previous.kind != "plugin",
           let token = ComposerToken.tokens(in: text).first(where: { $0.matchesSkill(previous.name) }) {
            text.removeSubrange(token.range)
        }
        extensions[agent] = item
        if item.kind != "plugin", !ComposerToken.tokens(in: text).contains(where: { $0.matchesSkill(item.name) }) {
            text += (text.isEmpty || text.last?.isWhitespace == true ? "" : " ") + "/" + item.name + " "
        }
    }

    var messageBody: String {
        if !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return text }
        let consultations = (references ?? []).filter { $0.replyAgent != nil }
        if !consultations.isEmpty {
            return consultations.allSatisfy { !($0.question ?? "").isEmpty } ? String(localized: "Combine the replies from the consulted conversations.") : ""
        }
        let skills = recipients.compactMap { extensions[$0].map { $0.kind == "plugin" ? $0.invocation : "/" + $0.name } }.joined(separator: " ")
        if skills.isEmpty, let references, !references.isEmpty { return references.map { String(localized: "“\($0.title)”") }.joined(separator: ", ") }
        return skills
    }

    var commandText: String {
        (references ?? []).reduce(text) { text, reference in
            // Preserve UTF-16 offsets when mapping addressed mentions back to the editor.
            let mask = String(repeating: " ", count: reference.title.utf16.count + 2)
            return text.replacingOccurrences(of: "«" + reference.title + "»", with: mask)
                .replacingOccurrences(of: "“" + reference.title + "”", with: mask)
        }
    }

    mutating func replaceRecipient(_ missing: Agent, with replacement: Agent?) {
        let commands = commandText
        let mentions = ComposerToken.addressedMentions(in: commands)
        guard !mentions.isEmpty else {
            if let replacement, agent == missing { agent = replacement }
            return
        }
        guard replacement != nil || route.isGroup else { return }
        var value = text
        for token in mentions.reversed() where token.mentionedAgent == missing {
            guard let range = Range(NSRange(token.range, in: commands), in: value) else { continue }
            if let replacement,
               let name = value.range(of: missing.mention, options: .caseInsensitive, range: range) {
                value.replaceSubrange(name, with: replacement.mention)
            } else if replacement == nil {
                let end = value[range.upperBound...].first == " " ? value.index(after: range.upperBound) : range.upperBound
                value.removeSubrange(range.lowerBound..<end)
            }
        }
        editText(value)
    }

    var explicitRecipients: [Agent] {
        guard text.contains("@") else { return [] }
        let mentioned = ComposerToken.addressees(in: commandText)
        return Agent.allCases.filter(mentioned.contains)
    }

    // TextKit uses UTF-16 offsets. A name in a quoted title or a handoff is not an address.
    var addressOffsets: Set<Int> {
        guard text.contains("@") else { return [] }
        let commands = commandText
        return Set(ComposerToken.addressedMentions(in: commands).map { NSRange($0.range, in: commands).location })
    }

    var obsoleteEnsemble: Bool {
        text.contains("@") && ComposerToken.tokens(in: commandText).contains { $0.trigger == "@" && $0.name.lowercased() == "ensemble" }
    }

    var route: ChatMode {
        ChatMode(recipients: explicitRecipients) ?? ChatMode(addressing: agent)
    }

    var nextDraft: Self { Self(agent: route.isGroup ? agent : route.primary) }
}

struct ChatComposer: View {
    @Binding var draft: AddressedDraft
    let project: Project
    let inbox: Inbox
    let location: Location
    /// The context reading is scoped to these messages.
    let messageIDs: [Int]
    let sending: Bool
    var focus: FocusState<Bool>.Binding
    @Binding var shortcut: String?
    var sendError: String? = nil
    let send: () -> Void
    @State private var showsExtensions = false
    @State private var showsProgress = false
    @State private var choices = ModelChoices.shared
    private var recipient: Agent { draft.route.primary }
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var canSend: Bool {
        !sending && !draft.messageBody.isEmpty && !draft.obsoleteEnsemble && draft.recipients.allSatisfy(choices.installed.contains)
    }

    var body: some View {
        ComposerInput(draft: $draft, project: project, inbox: inbox, location: location, sending: sending, focus: focus, shortcut: $shortcut, onSend: {
            if canSend { send() }
        }) {
            ForEach(draft.references ?? []) { reference in
                HStack(spacing: 6) {
                    TablerIcon("messages", size: 14)
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 8) { referenceDetails(reference) }
                        VStack(alignment: .leading, spacing: 2) { referenceDetails(reference) }
                    }
                    removeButton(String(localized: "Remove reference to \(reference.title)")) {
                        draft.references?.removeAll { $0.id == reference.id }
                    }
                }.font(.callout).foregroundStyle(ReviewColor.body).cueTooltip(reference.title)
            }
            ForEach(Agent.allCases) { agent in
                if let item = draft.extensions[agent], draft.recipients.contains(agent),
                   item.kind == "plugin" || !ComposerToken.tokens(in: draft.text).contains(where: { $0.matchesSkill(item.name) }) {
                    HStack(spacing: 6) {
                        AgentIdentityLabel(agent, title: "\(agent.rawValue) · \(item.name)").lineLimit(1)
                        removeButton(String(localized: "Remove \(item.name)")) { draft.extensions.removeValue(forKey: agent) }
                    }.font(.callout).foregroundStyle(ReviewColor.body)
                }
            }
            if draft.route.isGroup {
                ViewThatFits(in: .horizontal) {
                    Text(String(localized: "\(draft.recipients.count) sequential sends · \(recipientNames)"))
                        .fixedSize()
                    Text(String(localized: "\(draft.recipients.count) recipients · Sent in sequence"))
                }
                .font(.callout).foregroundStyle(ReviewColor.muted)
                .cueTooltip(recipientNames).accessibilityHint(recipientNames)
            } else if recipient != draft.agent, choices.installed.contains(recipient) {
                Text(String(localized: "\(recipient.rawValue) will stay selected after sending."))
                    .font(.callout).foregroundStyle(ReviewColor.muted).fixedSize(horizontal: false, vertical: true)
            }
            ViewThatFits(in: .horizontal) {
                toolbar(compact: false)
                toolbar(compact: true)
                VStack(alignment: .leading, spacing: 4) {
                    routingControls(compact: true).disabled(sending)
                    sendButton.frame(maxWidth: .infinity, alignment: .trailing)
                }
            }
            if let sendError {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Label {
                        VStack(alignment: .leading, spacing: 3) {
                            Text("Send not confirmed").font(.callout.weight(.medium))
                            Text(sendError).font(.callout).foregroundStyle(ReviewColor.body)
                                .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                        }
                    } icon: { TablerIcon("alert-circle", size: 15).foregroundStyle(.red) }
                    Spacer(minLength: 0)
                    Button("Try again", action: send).disabled(!canSend)
                }
                .foregroundStyle(ReviewColor.text)
                .modifier(CueEntrance(enabled: true, motion: CueMotion.status))
            }
            if draft.obsoleteEnsemble {
                Text(String(localized: "Replace @ensemble with mentions of the agents you want to include.")).font(.callout)
            } else if !choices.scanning, choices.installed.isEmpty {
                HStack {
                    Text("No compatible agents found.")
                    SettingsLink { Label(String(localized: "Agents and models"), tabler: "settings", size: 14) }
                }.font(.callout)
            } else if !choices.scanning, let missing = draft.recipients.first(where: { !choices.installed.contains($0) }) {
                unavailableAgent(missing)
            }
            if draft.recipients.contains(.claude), draft.models(over: inbox.models(for: location))[Agent.claude.rawValue]?.contains("fable") == true {
                Text(String(localized: "Fable may use credits depending on your subscription."))
                    .font(.callout).foregroundStyle(ReviewColor.saffron)
            }
        }
        .task(id: sending) {
            showsProgress = false
            guard sending else { return }
            // Lock sending immediately, but avoid flashing a spinner on fast local deliveries.
            do { try await Task.sleep(for: .milliseconds(180)) } catch { return }
            showsProgress = true
        }
        .sheet(isPresented: $showsExtensions) {
            ExtensionPicker(project: project, recipients: draft.recipients, initialAgent: recipient) { agent, item in
                draft.attach(item, to: agent)
            }
        }
        .padding(.horizontal, 16).padding(.bottom, 15).padding(.top, 6)
        .frame(maxWidth: 712)
    }

    private var recipientNames: String {
        draft.recipients.map(\.rawValue).formatted(.list(type: .and))
    }

    private func unavailableAgent(_ missing: Agent) -> some View {
        let warning = Label(String(localized: "\(missing.rawValue) is unavailable."),
                            tabler: "alert-circle", size: 15).foregroundStyle(ReviewColor.saffron)
        let recipients = draft.recipients
        let alternatives = choices.installed.filter { !recipients.contains($0) }
        let change = Menu {
            ForEach(alternatives) { agent in
                Button {
                    draft.replaceRecipient(missing, with: agent)
                    focus.wrappedValue = true
                } label: { AgentIdentityLabel(agent) }
            }
            if recipients.count > 1 {
                if !alternatives.isEmpty { Divider() }
                Button(String(localized: "Remove \(missing.rawValue)")) {
                    draft.replaceRecipient(missing, with: nil)
                    focus.wrappedValue = true
                }
            }
        } label: { Text("Change agent") }
            .fixedSize().disabled(sending)
        return ViewThatFits(in: .horizontal) {
            HStack {
                warning.fixedSize()
                Spacer()
                change
            }
            VStack(alignment: .leading, spacing: 6) {
                warning
                change
            }
        }
        .font(.callout)
    }

    @ViewBuilder private func referenceDetails(_ reference: DiscussionReference) -> some View {
        Text(reference.title).lineLimit(1).truncationMode(.middle)
        if let agent = reference.replyAgent {
            AgentIdentityLabel(agent, title: String(localized: "Reply from \(agent.rawValue)"))
        } else {
            Text(reference.scope.label).foregroundStyle(ReviewColor.muted)
        }
    }

    private func removeButton(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) { TablerIcon("circle-x", size: 15).frame(width: 24, height: 24) }
            .buttonStyle(WorkspaceRowStyle()).accessibilityLabel(title).cueTooltip(title).disabled(sending)
    }

    private func toolbar(compact: Bool) -> some View {
        HStack(spacing: 6) {
            routingControls(compact: compact).disabled(sending)
            Spacer(minLength: 0)
            sendButton
        }
    }

    private func routingControls(compact: Bool) -> some View {
        let explicit = draft.explicitRecipients
        let recipients = explicit.isEmpty ? [draft.agent] : explicit
        return HStack(spacing: compact ? 4 : 10) {
            extensionsButton
            if recipients.count > 1 {
                groupModels(compact: compact)
            } else if let agent = recipients.first, choices.options[agent] != nil {
                if explicit.isEmpty {
                    HStack(spacing: 4) {
                        AgentIcon(agent, size: 16)
                        agentMenu(compact: compact)
                    }
                }
                modelMenu(for: agent, mentioned: !explicit.isEmpty, compact: compact)
            }
            if recipients.contains(.claude) && choices.installed.contains(.claude) {
                ClaudeContextButton(project: project, messageIDs: messageIDs)
            }
            if recipients.contains(.codex) && choices.installed.contains(.codex) {
                CodexUsageButton(project: project, messageIDs: messageIDs)
            }
        }
        .font(.callout).foregroundStyle(ReviewColor.body)
        .menuStyle(.borderlessButton).controlSize(compact ? .small : .regular).fixedSize()
    }

    private func agentMenu(compact: Bool) -> some View {
        Menu {
            Picker("Agent", selection: $draft.agent) {
                ForEach(choices.installed) { AgentIdentityLabel($0).tag($0) }
            }.pickerStyle(.inline)
        } label: {
            Text(compact ? draft.agent.mention : draft.agent.rawValue).fontWeight(.medium)
        }
        .disabled(choices.installed.isEmpty)
        .accessibilityLabel("Agent").accessibilityValue(draft.agent.rawValue)
        .cueTooltip(String(localized: "Agent for this conversation"))
    }

    private func groupModels(compact: Bool) -> some View {
        Menu {
            ForEach(draft.recipients) { agent in
                Menu { modelOptions(for: agent) } label: { AgentIdentityLabel(agent) }
            }
        } label: {
            Label(compact ? String(localized: "Models") : String(localized: "Message models"), tabler: "list-details", size: 15)
        }
        .cueTooltip(String(localized: "This message only"))
    }

    private func modelMenu(for agent: Agent, mentioned: Bool, compact: Bool) -> some View {
        let id = draft.models(over: inbox.models(for: location))[agent.rawValue] ?? ""
        let title = id.isEmpty ? String(localized: "Automatic model") : choices.options[agent]?.first { $0.id == id }?.title ?? id
        let label = String(localized: "Model for \(agent.rawValue)")
        let scope = mentioned ? String(localized: "This message only") : String(localized: "Conversation")
        return Menu {
            modelOptions(for: agent)
        } label: {
            if compact {
                TablerIcon("list-details", size: 15)
            } else if mentioned {
                AgentIdentityLabel(agent, title: title).lineLimit(1).truncationMode(.middle).frame(maxWidth: 172)
            } else {
                Text(verbatim: title).lineLimit(1).truncationMode(.middle).frame(maxWidth: 172)
            }
        }
        .accessibilityLabel(label).accessibilityValue(title + " · " + scope)
        .cueTooltip(label + " · " + title + " · " + scope)
    }

    private func modelOptions(for agent: Agent) -> some View {
        let mentioned = draft.explicitRecipients.contains(agent)
        let selection = Binding<String?>(get: {
            mentioned ? draft.mentionModels?[agent] : inbox.modelOverride(for: agent, in: location)
        }, set: { value in
            if mentioned {
                var models = draft.mentionModels ?? [:]
                models[agent] = value
                draft.mentionModels = models.isEmpty ? nil : models
            } else {
                inbox.setModel(value, for: agent, in: location)
            }
        })
        let options = choices.options[agent] ?? []
        return Section(mentioned ? String(localized: "This message only") : String(localized: "Conversation")) {
            Picker(String(localized: "Model for \(agent.rawValue)"), selection: selection) {
                Text(mentioned ? String(localized: "Use conversation settings") : String(localized: "Use Cue settings"))
                    .tag(String?.none)
                ForEach(options) { option in Text(option.title).tag(Optional(option.id)) }
                if let current = selection.wrappedValue, !options.contains(where: { $0.id == current }) {
                    Text(verbatim: current).tag(Optional(current))
                }
            }.pickerStyle(.inline)
        }
    }

    private var extensionsButton: some View {
        Button { showsExtensions = true } label: {
            TablerIcon("puzzle", size: 17).frame(width: 26, height: 26)
        }
        .buttonStyle(WorkspaceRowStyle())
        .accessibilityLabel(String(localized: "Installed extensions")).cueTooltip(String(localized: "Installed extensions · Type / to choose a skill"))
    }

    private var sendButton: some View {
        let ready = canSend
        let action = sending ? String(localized: "Sending…") : String(localized: "Send to \(recipientNames)")
        return Button(action: send) {
            ZStack {
                if sending && showsProgress {
                    if reduceMotion {
                        TablerIcon("clock", size: 17).foregroundStyle(ReviewColor.muted)
                    } else {
                        ProgressView().controlSize(.small).tint(ReviewColor.text)
                    }
                } else {
                    TablerIcon("send", size: 17)
                        .foregroundStyle(ready ? ReviewColor.onSaffron : ReviewColor.muted)
                        .offset(x: sending && !reduceMotion ? 1 : 0, y: sending && !reduceMotion ? -1 : 0)
                }
            }
            .frame(width: 32, height: 32)
            .background(ready ? ReviewColor.saffron : ReviewColor.button, in: Circle())
            .overlay { Circle().strokeBorder(ready ? .clear : ReviewColor.border) }
            .animation(reduceMotion ? nil : CueMotion.feedback, value: sending)
            .animation(reduceMotion ? nil : CueMotion.dismiss, value: showsProgress)
        }
        .buttonStyle(SendButtonStyle())
        .keyboardShortcut(.return, modifiers: .command)
        .disabled(!ready)
        .accessibilityLabel(action)
        .cueTooltip(sending ? action : action + "\n" + String(localized: "Return to send, Shift-Return for a new line"))
    }
}

private struct SendButtonStyle: ButtonStyle {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .opacity(configuration.isPressed ? 0.82 : 1)
            .scaleEffect(configuration.isPressed && !reduceMotion ? 0.97 : 1)
            .animation(reduceMotion || configuration.isPressed ? nil : CueMotion.feedback,
                       value: configuration.isPressed)
    }
}
