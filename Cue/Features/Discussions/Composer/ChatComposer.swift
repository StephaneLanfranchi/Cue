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
        let automatic = ModelOption(id: "", title: String(localized: "Default"))
        options = options.filter { binaries[$0.key] != nil }
        issues = [:]
        for agent in binaries.keys where options[agent] == nil { options[agent] = [automatic] }
        await withTaskGroup(of: (Agent, Catalog?).self) { group in
            for agent in binaries.keys {
                group.addTask(priority: .utility) {
                    let catalog = try? await LocalMail.report(Catalog.self, arguments: ["--agent-models", agent.rawValue], searchPath: searchPath)
                    return (agent, catalog)
                }
            }
            for await (agent, catalog) in group {
                if let catalog {
                    options[agent] = catalog.installed ? [automatic] + catalog.models : nil
                    issues[agent] = catalog.issue
                } else {
                    issues[agent] = String(localized: "The model list is unavailable.")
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
    let onError: (String) -> Void
    var body: some View {
        let options = choices.options[agent] ?? []
        Picker(agent.rawValue, selection: Binding(get: { choices.values[agent.rawValue] ?? "" }, set: { id in
            do { try choices.set(id, for: agent) } catch { onError(error.localizedDescription) }
        })) {
            ForEach(options) { option in
                Text(option.title).tag(option.id)
            }
            if let current = choices.values[agent.rawValue], !options.contains(where: { $0.id == current }) {
                Text(current).tag(current)
            }
        }.accessibilityLabel(String(localized: "Model for \(agent.rawValue)"))
    }
}

struct AddressedDraft: Codable {
    var text = ""
    var agent: Agent = .claude
    var extensions: [Agent: MailExtension] = [:]
    var references: [DiscussionReference]?

    /// Choices made with @ apply only to this message. Older saved drafts have no choices.
    var mentionModels: [Agent: String]?
    var recipients: [Agent] { route.recipients }

    func models(over defaults: [String: String]) -> [String: String] {
        var result = defaults
        for (agent, model) in mentionModels ?? [:] where explicitRecipients.contains(agent) { result[agent.rawValue] = model }
        return result
    }

    mutating func editText(_ value: String) {
        let before = ComposerToken.tokens(in: text)
        let after = ComposerToken.tokens(in: value)
        extensions = extensions.filter { _, item in
            item.kind == "plugin" || !before.contains { $0.matchesSkill(item.name) } || after.contains { $0.matchesSkill(item.name) }
        }
        text = value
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
            text.replacingOccurrences(of: "«" + reference.title + "»", with: "")
                .replacingOccurrences(of: "“" + reference.title + "”", with: "")
        }
    }

    var explicitRecipients: [Agent] {
        let mentioned = ComposerToken.addressees(in: commandText)
        return Agent.allCases.filter(mentioned.contains)
    }

    var obsoleteEnsemble: Bool {
        ComposerToken.tokens(in: commandText).contains { $0.trigger == "@" && $0.name.lowercased() == "ensemble" }
    }

    var route: ChatMode {
        ChatMode(recipients: explicitRecipients) ?? ChatMode(addressing: agent, consult: false)
    }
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
    let send: () -> Void
    let onError: (String) -> Void
    @State private var showsExtensions = false
    @State private var choices = ModelChoices.shared
    private var recipient: Agent { draft.route.primary }
    private var consulting: Bool { draft.route.replies > 1 }

    private var canSend: Bool {
        !sending && !draft.messageBody.isEmpty && !draft.obsoleteEnsemble && draft.recipients.allSatisfy(choices.installed.contains)
    }

    var body: some View {
        ComposerInput(draft: $draft, project: project, inbox: inbox, location: location, sending: sending, focus: focus, onSend: {
            if canSend { send() }
        }) {
            ForEach(draft.references ?? []) { reference in
                HStack(spacing: 6) {
                    TablerIcon("messages", size: 14)
                    Text(reference.title).lineLimit(1)
                    if let agent = reference.replyAgent {
                        AgentIdentityLabel(agent, title: String(localized: "Reply from \(agent.rawValue)"))
                    } else { Text(reference.scope.label).foregroundStyle(ReviewColor.muted) }
                    Button { draft.references?.removeAll { $0.id == reference.id } } label: { TablerIcon("circle-x", size: 14) }
                        .buttonStyle(.plain).accessibilityLabel(String(localized: "Remove reference to \(reference.title)"))
                }.font(.caption)
            }
            ForEach(Agent.allCases) { agent in
                if let item = draft.extensions[agent], draft.recipients.contains(agent),
                   item.kind == "plugin" || !ComposerToken.tokens(in: draft.text).contains(where: { $0.matchesSkill(item.name) }) {
                    HStack(spacing: 6) {
                        AgentIdentityLabel(agent, title: "\(agent.rawValue) · \(item.name)").lineLimit(1)
                        Button { draft.extensions.removeValue(forKey: agent) } label: { TablerIcon("circle-x", size: 16) }
                            .buttonStyle(.plain).accessibilityLabel(String(localized: "Remove \(item.name)"))
                    }.font(.caption).foregroundStyle(.secondary)
                }
            }
            if draft.route.isGroup {
                VStack(alignment: .leading, spacing: 3) {
                    Text(String(localized: "Group message · Sent in sequence")).font(.callout.weight(.medium))
                    Text(String(localized: "To work in parallel, assign two independent steps in the shared plan to Claude Code and Codex and ask them to start."))
                        .font(.caption).foregroundStyle(ReviewColor.muted)
                }.accessibilityElement(children: .combine)
            }
            HStack(spacing: 7) {
                extensionsButton
                if draft.explicitRecipients.isEmpty {
                    AgentIdentityLabel(recipient, title: String(localized: "To \(recipient.rawValue)"), size: 12).font(.caption).foregroundStyle(ReviewColor.muted)
                }
                Spacer()
                usageAndSend
            }
            if draft.obsoleteEnsemble {
                Text(String(localized: "Replace @ensemble with mentions of the agents you want to include.")).font(.callout)
            } else if !choices.scanning, let missing = draft.recipients.first(where: { !choices.installed.contains($0) }) {
                Text(String(localized: "\(missing.rawValue) is unavailable. Type @ to choose an installed agent.")).font(.callout)
            }
            if draft.recipients.contains(.claude), draft.models(over: inbox.models(for: location))[Agent.claude.rawValue]?.contains("fable") == true {
                Text(String(localized: "Fable may use credits depending on your subscription."))
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .sheet(isPresented: $showsExtensions) {
            ExtensionPicker(project: project, recipients: draft.recipients, initialAgent: recipient) { agent, item in
                if !consulting { draft.agent = agent }
                draft.attach(item, to: agent)
            }
        }
        .padding(.horizontal, 16).padding(.bottom, 15).padding(.top, 6)
        .frame(maxWidth: 712)
    }

    private var extensionsButton: some View {
        Button { showsExtensions = true } label: {
            TablerIcon("puzzle", size: 17).frame(width: 26, height: 26)
        }
        .buttonStyle(WorkspaceRowStyle())
        .accessibilityLabel(String(localized: "Installed extensions")).help(String(localized: "Installed extensions"))
    }

    private var usageAndSend: some View {
        HStack(spacing: 3) {
            if draft.recipients.contains(.claude) {
                ClaudeContextButton(project: project, messageIDs: messageIDs)
            }
            if draft.recipients.contains(.codex) {
                CodexUsageButton(project: project, messageIDs: messageIDs)
            }
            Button(action: send) {
                TablerIcon("send", size: 16).frame(width: 28, height: 28)
                    .foregroundStyle(canSend ? ReviewColor.onSaffron : ReviewColor.muted)
                    .background(canSend ? ReviewColor.saffron : ReviewColor.button, in: Circle())
            }.buttonStyle(.plain)
                .keyboardShortcut(.return, modifiers: .command)
                .disabled(!canSend)
                .accessibilityLabel(String(localized: "Send")).help(String(localized: "Return to send, Shift-Return for a new line"))
        }.fixedSize()
    }
}
