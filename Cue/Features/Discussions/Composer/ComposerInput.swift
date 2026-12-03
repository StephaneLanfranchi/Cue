import SwiftUI

/// Match whole invocations and skip code spans before considering their contents.
struct ComposerToken: Equatable {
    let range: Range<String.Index>
    let trigger: Character
    let name: String

    private static let pattern = try! NSRegularExpression(
        pattern: #"(?s:\x60{3}.*?(?:\x60{3}|\z))|\x60[^\x60\n]*(?:\x60|(?=\n|\z))|(?<![\w.%+/@-])([/@])([\w.:-]*)(?![/\w-])"#)

    static func tokens(in text: String) -> [Self] {
        pattern.matches(in: text, range: NSRange(text.startIndex..., in: text)).compactMap { match in
            guard match.range(at: 1).location != NSNotFound, let range = Range(match.range, in: text),
                  let trigger = text[range].first else { return nil }
            return Self(range: range, trigger: trigger, name: String(text[range].dropFirst()))
        }
    }

    // In “@Codex demande à @Claude…”, the second name belongs to the instruction
    // for Codex. The agent can send its own message to Claude from that turn.
    private static let peerObject = try! NSRegularExpression(
        pattern: #"""
        (?ix) \b (?:
            (?: demande[rz]? | confi(?:e[rz]?|ez) | dél[èé]gu(?:e[rz]?) | transmets? | envoie[rz]? |
                discute[rz]? | échange[rz]? | travaille[rz]? | delegate | hand | talk | work )
                \b [^@.!?;:\n]*? \b (?: à | avec | de | to | with )
          | (?: consult(?:e[rz]?)? | contact(?:e[rz]?)? | sollicite[rz]? | interroge[rz]? | ask )
                (?: \s+ (?: pas | jamais | plus ) )?
        ) \s+ $
        """#)

    static func addressees(in text: String) -> [Agent] {
        let mentions = tokens(in: text)
        return mentions.compactMap { token in
            guard let agent = token.mentionedAgent else { return nil }
            let prefix = text[..<token.range.lowerBound]
            if Agent.collaborators.contains(agent),
               peerObject.firstMatch(in: text, options: [.withTransparentBounds],
                                     range: NSRange(prefix.startIndex..<prefix.endIndex, in: text)) != nil {
                return nil
            }
            return agent
        }
    }

    private static let referencePattern = try! NSRegularExpression(
        pattern: #"(?is:\x60{3}.*?(?:\x60{3}|\z))|\x60[^\x60\n]*(?:\x60|(?=\n|\z))|(?i:(?<![\w/])(?:#|(?:la|une|the|a)\s+(?:discussion|conversation)\s+[«“"]?))([^\n#@/\x60»”"]*)[»”"]?\z"#)

    static func reference(in text: String, at cursor: String.Index) -> Self? {
        // The native editor can publish its new selection one update before the new text.
        guard cursor >= text.startIndex, cursor <= text.endIndex,
              let boundary = cursor.samePosition(in: text) else { return nil }
        let prefix = String(text[..<boundary])
        guard let match = referencePattern.matches(in: prefix, range: NSRange(prefix.startIndex..., in: prefix)).last,
              match.range(at: 1).location != NSNotFound, let range = Range(match.range, in: text),
              let query = Range(match.range(at: 1), in: text) else { return nil }
        return Self(range: range, trigger: "#", name: String(text[query]))
    }

    /// A command before the first address is shared. Consecutive addresses share the next command.
    static func recipients(before token: Self, in text: String, fallback: [Agent]) -> [Agent] {
        let mentions = tokens(in: text).filter { $0.range.upperBound <= token.range.lowerBound && $0.mentionedAgent != nil }
        guard let last = mentions.last else { return fallback }
        var members: [Agent] = []
        var next = last.range.upperBound
        for mention in mentions.reversed() {
            if mention != last {
                let separator = String(text[mention.range.upperBound..<next])
                guard separator.range(of: #"(?i)^(?:[\s,&+/;:]|\bet\b|\band\b)*$"#, options: .regularExpression) != nil else { break }
            }
            if let agent = mention.mentionedAgent, fallback.contains(agent), !members.contains(agent) { members.append(agent) }
            next = mention.range.lowerBound
        }
        return members
    }

    /// Also support a fully typed or pasted command when the user skips the suggestions.
    static func resolveSkills(in draft: AddressedDraft, project: Project) async throws -> [Agent: MailExtension] {
        var selected = draft.extensions
        let commands = tokens(in: draft.commandText).filter { $0.trigger == "/" && !$0.name.isEmpty }
        guard !commands.isEmpty else { return selected }
        var catalogs: [Agent: [MailExtension]] = [:]
        for agent in draft.recipients {
            catalogs[agent] = try await ExtensionCatalog.load(agent: agent.rawValue, project: project.directory)
        }
        for command in commands {
            let matches = recipients(before: command, in: draft.commandText, fallback: draft.recipients).compactMap { agent -> (Agent, MailExtension)? in
                guard let item = catalogs[agent]?.first(where: {
                    $0.canSelect && $0.kind != "plugin" && command.matchesSkill($0.name)
                }) else { return nil }
                return (agent, item)
            }
            let picked = matches.filter { selected[$0.0]?.id == $0.1.id }
            if !picked.isEmpty { continue }
            guard matches.count <= 1 else {
                throw MailError(String(localized: "Both agents offer /\(command.name). Choose its recipient from the suggestions."))
            }
            if let (agent, item) = matches.first {
                if let previous = selected[agent], previous.id != item.id {
                    throw MailError(String(localized: "Choose one skill per message for \(agent.rawValue)."))
                }
                selected[agent] = item
            }
        }
        return selected
    }
}

extension ComposerToken {
    func matchesSkill(_ skill: String) -> Bool {
        trigger == "/" && (name.caseInsensitiveCompare(skill) == .orderedSame ||
            name.trimmingCharacters(in: CharacterSet(charactersIn: ".:")).caseInsensitiveCompare(skill) == .orderedSame)
    }

    var mentionedAgent: Agent? {
        guard trigger == "@" else { return nil }
        return Agent.allCases.first { $0.mention.caseInsensitiveCompare(name.trimmingCharacters(in: CharacterSet(charactersIn: ".:"))) == .orderedSame }
    }


}

private struct MentionEditor: NSViewRepresentable {
    @Binding var text: String
    @Binding var selection: TextSelection?
    var focus: FocusState<Bool>.Binding
    let enabled: Bool
    let skills: [Agent: String]
    let lookupOpen: Bool
    let onCommand: (Selector) -> Bool

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSTextView.scrollableTextView()
        let editor = scroll.documentView as! NSTextView
        AgentCartoucheLayout.install(in: editor)
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        editor.drawsBackground = false
        editor.isRichText = false
        editor.isAutomaticTextReplacementEnabled = false
        editor.allowsUndo = true
        editor.font = .preferredFont(forTextStyle: .body)
        editor.textColor = .labelColor
        editor.textContainerInset = NSSize(width: 0, height: 2)
        editor.textContainer?.lineFragmentPadding = 0
        editor.setAccessibilityLabel(String(localized: "Message"))
        editor.setAccessibilityHelp(String(localized: "Type @ to mention an agent, / to use a skill, or # to reference a conversation."))
        editor.delegate = context.coordinator
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        let editor = scroll.documentView as! NSTextView
        let coordinator = context.coordinator
        let skillsChanged = coordinator.parent.skills != skills
        coordinator.parent = self
        editor.isEditable = enabled
        if editor.string != text && !editor.hasMarkedText() {
            coordinator.updating = true
            editor.string = text
            if let selection, case let .selection(range) = selection.indices,
               let lower = range.lowerBound.samePosition(in: text), let upper = range.upperBound.samePosition(in: text) {
                editor.setSelectedRange(NSRange(lower..<upper, in: text))
            }
            coordinator.style(editor)
            coordinator.updating = false
        } else if skillsChanged && !editor.hasMarkedText() {
            coordinator.style(editor)
        }
        if focus.wrappedValue && !lookupOpen && editor.window?.isKeyWindow == true && editor.window?.firstResponder !== editor {
            DispatchQueue.main.async { [weak editor] in
                guard let editor, coordinator.parent.focus.wrappedValue, !coordinator.parent.lookupOpen else { return }
                editor.window?.makeFirstResponder(editor)
            }
        }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: NSScrollView, context: Context) -> CGSize? {
        guard let width = proposal.width, width.isFinite,
              let editor = nsView.documentView as? NSTextView, let font = editor.font else { return nil }
        let line = ceil(font.ascender - font.descender + font.leading)
        let height = (text + " ").boundingRect(with: NSSize(width: max(1, width - 8), height: .greatestFiniteMagnitude),
                                               options: [.usesLineFragmentOrigin, .usesFontLeading], attributes: [.font: font]).height
        return CGSize(width: width, height: max(2 * line, min(7 * line, ceil(height))) + 4)
    }

    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: MentionEditor
        var updating = false
        init(_ parent: MentionEditor) { self.parent = parent }

        func style(_ editor: NSTextView) {
            guard let storage = editor.textStorage else { return }
            let font = NSFont.preferredFont(forTextStyle: .body)
            let base: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: NSColor.labelColor]
            storage.beginEditing()
            storage.setAttributes(base, range: NSRange(location: 0, length: storage.length))
            AgentCartoucheLayout.style(storage, allowed: Agent.allCases, skills: parent.skills, font: font)
            storage.endEditing()
            editor.typingAttributes = base
        }

        func textDidBeginEditing(_ note: Notification) { parent.focus.wrappedValue = true }
        func textDidEndEditing(_ note: Notification) { parent.focus.wrappedValue = false }

        func textDidChange(_ note: Notification) {
            guard !updating, let editor = note.object as? NSTextView, !editor.hasMarkedText() else { return }
            parent.text = editor.string
            updateSelection(editor)
            style(editor)
        }

        private func updateSelection(_ editor: NSTextView) {
            if let range = Range(editor.selectedRange(), in: editor.string) {
                parent.selection = TextSelection(range: range)
            }
        }

        func textViewDidChangeSelection(_ note: Notification) {
            guard !updating, let editor = note.object as? NSTextView,
                  parent.text == editor.string, !editor.hasMarkedText() else { return }
            updateSelection(editor)
        }

        func textView(_ textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
            guard !textView.hasMarkedText(), !parent.lookupOpen else { return false }
            if commandSelector == #selector(NSResponder.insertNewline(_:)),
               let event = NSApp.currentEvent {
                let modifiers = event.modifierFlags.intersection([.shift, .option, .control, .command])
                guard modifiers.isEmpty else { return false }
                if event.isARepeat { return true }
            }
            return parent.onCommand(commandSelector)
        }
    }
}

private struct MentionLookup: Identifiable {
    let id = UUID()
    let token: ComposerToken
}

private struct MentionResult: Identifiable {
    let agent: Agent
    let model: ModelOption
    var isDefault = false
    var id: String { agent.rawValue + "/" + model.id }
    var title: String { model.title }
    var detail: String { agent.rawValue }
}

private struct MentionSearch: View {
    @State var query: String
    let selected: [Agent]
    let selectedModels: [Agent: String]
    let defaults: [String: String]
    let project: Project
    @State private var autoTitles: [Agent: String] = [:]
    let choose: (Agent, String) -> Void
    let cancel: () -> Void
    @FocusState private var searching: Bool
    @State private var index = 0

    private var results: [MentionResult] {
        let catalog = ModelChoices.shared
        let sorted = [true, false].flatMap { isDefault in
            catalog.installed.flatMap { agent -> [MentionResult] in
                let options = catalog.options[agent] ?? []
                let defaultID = defaults[agent.rawValue] ?? ""
                if isDefault {
                    let title = options.first { $0.id == defaultID && !$0.id.isEmpty }?.title ??
                        (defaultID.isEmpty ? autoTitles[agent] ?? String(localized: "Default") : defaultID)
                    return [MentionResult(agent: agent, model: ModelOption(id: defaultID, title: title), isDefault: true)]
                }
                return options.filter { $0.id != defaultID }.map { MentionResult(agent: agent, model: $0) }
            }
        }
        return sorted.filter { row in
            query.isEmpty || [row.title, row.detail, row.model.id, row.agent.mention]
                .contains { $0.localizedCaseInsensitiveContains(query) }
        }
    }

    var body: some View {
        let rows = results
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(String(localized: "Mention an Agent")).font(.headline)
                Spacer()
                Button(action: cancel) { TablerIcon("x", size: 15) }.buttonStyle(WorkspaceRowStyle()).accessibilityLabel(String(localized: "Close"))
            }.padding(.horizontal, 6)
            HStack {
                TablerIcon("search", size: 15).foregroundStyle(ReviewColor.muted)
                TextField(String(localized: "Search agents or models…"), text: $query)
                    .textFieldStyle(.plain).focused($searching).accessibilityLabel(String(localized: "Search agents or models"))
                    .onKeyPress(keys: [.upArrow, .downArrow, .return, .escape]) { key in
                        if key.key == .escape { cancel(); return .handled }
                        guard !rows.isEmpty else { return .handled }
                        if key.key == .upArrow { index = max(0, index - 1) }
                        else if key.key == .downArrow { index = min(rows.count - 1, index + 1) }
                        else { let row = rows[min(index, rows.count - 1)]; choose(row.agent, row.model.id) }
                        return .handled
                    }
            }.padding(.horizontal, 10).padding(.vertical, 8).background(ReviewColor.list, in: RoundedRectangle(cornerRadius: 7))
                .overlay { RoundedRectangle(cornerRadius: 7).strokeBorder(ReviewColor.border).allowsHitTesting(false) }
            if rows.isEmpty {
                Text(ModelChoices.shared.scanning ? String(localized: "Searching for agents…") : String(localized: "No matching agents or models"))
                    .font(.callout).foregroundStyle(ReviewColor.muted).padding(6)
            } else {
                ScrollViewReader { scroll in
                    ScrollView {
                        LazyVStack(spacing: 1) {
                            ForEach(rows) { row in
                                if rows.first(where: { $0.isDefault == row.isDefault })?.id == row.id {
                                    Text(row.isDefault ? String(localized: "Default models") : String(localized: "Other models"))
                                        .font(.caption.weight(.medium)).foregroundStyle(ReviewColor.muted)
                                        .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 9).padding(.top, 6)
                                }
                                Button { choose(row.agent, row.model.id) } label: {
                                    HStack {
                                        AgentIcon(row.agent, size: 15)
                                            .frame(width: 25, height: 25)
                                            .overlay { RoundedRectangle(cornerRadius: 6).strokeBorder(ReviewColor.border) }
                                        Text(row.title).lineLimit(1)
                                        Spacer()
                                        Text(row.detail).font(.caption).foregroundStyle(ReviewColor.muted)
                                        if selected.contains(row.agent), (selectedModels[row.agent] ?? defaults[row.agent.rawValue] ?? "") == row.model.id {
                                            TablerIcon("check", size: 13).foregroundStyle(ReviewColor.saffron)
                                        }
                                    }.padding(.horizontal, 7).frame(height: 38).contentShape(Rectangle())
                                }.buttonStyle(WorkspaceRowStyle()).id(row.id)
                                    .background(rows.indices.contains(index) && rows[index].id == row.id ? ReviewColor.selected : .clear,
                                                in: RoundedRectangle(cornerRadius: 5))
                            }
                        }
                    }.frame(height: min(CGFloat(rows.count) * 39 + 48, 270))
                    .onChange(of: index) { _, i in if rows.indices.contains(i) { scroll.scrollTo(rows[i].id) } }
                }
            }
            Divider()
            HStack {
                if selected.isEmpty { Text(String(localized: "This message only")) }
                else { ForEach(selected) { AgentIdentityLabel($0, title: $0.mention, size: 12) } }
                Spacer()
                Text(String(localized: "esc  Close"))
            }.font(.caption).foregroundStyle(ReviewColor.muted).padding(.horizontal, 5).padding(.vertical, 3)
        }.padding(10).frame(width: 390).background(ReviewColor.panel)
            .task(id: ModelChoices.shared.installed) { autoTitles = await ModelChoices.shared.automaticTitles(in: project.directory) }
            .onAppear { searching = true }.onChange(of: query) { index = 0 }
    }
}

private enum ComposerSuggestion: Hashable, Identifiable {
    case skill(Agent, MailExtension), reference(Location, String, String)

    var id: Self { self }
    var title: String {
        switch self {
        case .skill(_, let item): "/" + item.name
        case .reference(_, let title, _): title
        }
    }
    var detail: String {
        switch self {
        case .reference(_, _, let detail): detail
        case .skill(let agent, let item): "\(agent.rawValue) · \(item.scopeName)"
        }
    }
}

struct ComposerInput<Controls: View>: View {
    @Binding var draft: AddressedDraft
    let project: Project
    let inbox: Inbox
    let location: Location
    let sending: Bool
    var focus: FocusState<Bool>.Binding
    let onSend: () -> Void
    @ViewBuilder let controls: () -> Controls
    @State private var selection: TextSelection?
    @State private var highlighted = 0
    @State private var lookup: MentionLookup?
    @State private var dismissed: ComposerToken?
    @State private var catalogs: [Agent: [MailExtension]] = [:]
    @State private var catalogError: String?

    @State private var preview: ReferenceMatch?
    @State private var referenceToken: ComposerToken?
    @State private var referenceInput = ""

    private var activeToken: ComposerToken? {
        guard focus.wrappedValue, !sending else { return nil }
        let cursor: String.Index
        if let selection {
            guard case let .selection(range) = selection.indices, range.isEmpty else { return nil }
            cursor = range.lowerBound
        } else {
            cursor = draft.text.endIndex
        }
        return ComposerToken.reference(in: draft.text, at: cursor) ?? ComposerToken.tokens(in: draft.text).first { $0.range.upperBound == cursor }
    }

    private var token: ComposerToken? { activeToken == dismissed ? nil : activeToken }

    private var catalogAgents: [Agent] {
        guard let token, token.trigger == "/" else { return [] }
        return ComposerToken.recipients(before: token, in: draft.text, fallback: draft.recipients)
    }

    private var visibleSkills: [Agent: String] {
        var skills = draft.extensions.filter { $0.value.kind != "plugin" }.mapValues(\.name)
        for token in ComposerToken.tokens(in: draft.text) where token.trigger == "/" {
            let agents = ComposerToken.recipients(before: token, in: draft.text, fallback: draft.recipients)
            for agent in agents where skills[agent] == nil {
                if let item = catalogs[agent]?.first(where: { $0.canSelect && $0.kind != "plugin" && token.matchesSkill($0.name) }) {
                    skills[agent] = item.name
                }
            }
        }
        return skills.filter { draft.recipients.contains($0.key) }
    }

    private func suggestions(for token: ComposerToken) -> [ComposerSuggestion] {
        if token.trigger == "#" {
            return inbox.referenceMatches(token.name, excluding: location).map {
                .reference($0.id, $0.title, $0.projectName)
            }
        }
        if token.trigger == "@" { return [] }
        let matches = catalogAgents.flatMap { agent in
            (catalogs[agent] ?? []).filter {
                $0.canSelect && $0.kind != "plugin" &&
                (token.name.isEmpty || $0.name.localizedCaseInsensitiveContains(token.name))
            }.map { ComposerSuggestion.skill(agent, $0) }
        }
        guard !token.name.isEmpty else { return matches }
        let prefix = "/" + token.name.lowercased()
        return matches.sorted { lhs, rhs in
            lhs.title.lowercased().hasPrefix(prefix) && !rhs.title.lowercased().hasPrefix(prefix)
        }
    }

    var body: some View {
        let current = token
        let rows = current.map(suggestions) ?? []
        VStack(alignment: .leading, spacing: 5) {
            if let current, !rows.isEmpty || current.trigger != "@" {
                VStack(alignment: .leading, spacing: 0) {
                    if !rows.isEmpty {
                        ScrollViewReader { scroll in
                            ScrollView {
                                LazyVStack(spacing: 1) {
                                    ForEach(rows) { row in
                                        let selected = rows.indices.contains(highlighted) && rows[highlighted].id == row.id
                                        Button { accept(row, for: current) } label: {
                                            HStack(spacing: 8) {
                                                TablerIcon(current.trigger == "/" ? "puzzle" : "messages", size: 15)
                                                    .foregroundStyle(ReviewColor.muted)
                                                Text(row.title).lineLimit(1)
                                                Spacer()
                                                if case .skill(let agent, _) = row {
                                                    AgentIdentityLabel(agent, title: row.detail, size: 12).font(.caption).foregroundStyle(ReviewColor.muted).lineLimit(1)
                                                } else {
                                                    Text(row.detail).font(.caption).foregroundStyle(ReviewColor.muted).lineLimit(1)
                                                }
                                            }.padding(.horizontal, 6).frame(height: 29).contentShape(Rectangle())
                                        }
                                        .buttonStyle(WorkspaceRowStyle())
                                        .background(selected ? ReviewColor.selected : .clear,
                                                    in: RoundedRectangle(cornerRadius: 5))
                                        .accessibilityAddTraits(selected ? .isSelected : [])
                                    }
                                }
                            }
                            .frame(height: min(CGFloat(rows.count) * 30, 150))
                            .onChange(of: highlighted) { _, index in
                                if rows.indices.contains(index) { scroll.scrollTo(rows[index].id) }
                            }
                        }
                    } else if current.trigger == "#" {
                        Text(String(localized: "No matching conversations")).font(.caption).foregroundStyle(ReviewColor.muted)
                    } else if current.trigger == "/" {
                        Text(catalogError ?? (catalogAgents.contains { catalogs[$0] == nil }
                            ? String(localized: "Loading skills…") : String(localized: "No matching skills")))
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                .padding(6).frame(maxWidth: 300, alignment: .leading)
                .background(ReviewColor.panel, in: RoundedRectangle(cornerRadius: 10))
                .overlay { RoundedRectangle(cornerRadius: 10).strokeBorder(ReviewColor.border).allowsHitTesting(false) }
                .shadow(color: .black.opacity(0.12), radius: 5, y: 2)
            }
            VStack(alignment: .leading, spacing: 9) {
                MentionEditor(text: Binding(get: { draft.text }, set: { draft.editText($0) }), selection: $selection, focus: focus, enabled: !sending, skills: visibleSkills, lookupOpen: lookup != nil) { command in
                    guard let current, current.trigger != "@", !rows.isEmpty else {
                        guard command == #selector(NSResponder.insertNewline(_:)) else { return false }
                        onSend()
                        return true
                    }
                    switch command {
                    case #selector(NSResponder.moveUp(_:)): highlighted = max(0, highlighted - 1)
                    case #selector(NSResponder.moveDown(_:)): highlighted = min(rows.count - 1, highlighted + 1)
                    case #selector(NSResponder.insertNewline(_:)), #selector(NSResponder.insertTab(_:)):
                        accept(rows[min(highlighted, rows.count - 1)], for: current)
                    case #selector(NSResponder.cancelOperation(_:)): dismissed = current
                    default: return false
                    }
                    return true
                }
                    .focused(focus)
                    .overlay(alignment: .topLeading) {
                        if draft.text.isEmpty {
                            Text(String(localized: "Write a message… Type @ to mention an agent")).foregroundStyle(ReviewColor.muted)
                                .padding(.top, 2).allowsHitTesting(false).accessibilityHidden(true)
                        }
                    }
                    .padding(.horizontal, 3).padding(.top, 3)
                    .popover(item: $lookup, arrowEdge: .top) { lookup in
                        MentionSearch(query: lookup.token.name, selected: draft.explicitRecipients, selectedModels: draft.mentionModels ?? [:],
                                      defaults: inbox.models(for: location), project: project) { agent, model in
                            finishMention(lookup.token, agent: agent, model: model)
                        } cancel: {
                            finishMention(lookup.token, agent: nil, model: nil)
                        }
                    }
                controls()
            }.padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(ReviewColor.panel, in: RoundedRectangle(cornerRadius: 17))
                .overlay { RoundedRectangle(cornerRadius: 17).strokeBorder(ReviewColor.border).allowsHitTesting(false) }
        }
        .sheet(item: $preview) { match in
            ReferencePreview(match: match, recipients: draft.recipients) { reference in
                guard draft.text == referenceInput, let token = referenceToken, let live = ComposerToken.reference(in: draft.text, at: token.range.upperBound),
                      token == live else { return }
                var updated = draft
                var refs = updated.references ?? []
                refs.removeAll { $0.id == reference.id }
                refs.append(reference)
                updated.references = refs
                let standalone = updated.text.trimmingCharacters(in: .whitespacesAndNewlines) == String(updated.text[live.range])
                let original = updated.text[live.range]
                let prefix = original.hasPrefix("#") ? "" : original.split(whereSeparator: \.isWhitespace).prefix(2).joined(separator: " ") + " "
                updated.text.replaceSubrange(live.range, with: standalone ? "" : prefix + String(localized: "“\(reference.title)”") + " ")
                draft = updated
                selection = TextSelection(insertionPoint: updated.text.endIndex)
            }
        }
        .onChange(of: activeToken) { _, token in
            highlighted = 0
            if let token, token.trigger == "@", lookup == nil, token != dismissed {
                dismissed = token
                lookup = MentionLookup(token: token)
            } else if let token, token.trigger != "@" { dismissed = nil }
        }
        .onChange(of: draft.text) {
            if let dismissed, !ComposerToken.tokens(in: draft.text).contains(dismissed) { self.dismissed = nil }
        }
        .task(id: catalogAgents) {
            catalogError = nil
            for agent in catalogAgents where catalogs[agent] == nil {
                do {
                    let items = try await ExtensionCatalog.load(agent: agent.rawValue, project: project.directory)
                    guard !Task.isCancelled else { return }
                    catalogs[agent] = items
                } catch {
                    guard !Task.isCancelled else { return }
                    catalogError = error.localizedDescription
                }
            }
        }
    }

    private func finishMention(_ token: ComposerToken, agent: Agent?, model: String?) {
        guard let live = ComposerToken.tokens(in: draft.text).first(where: { $0 == token }) else {
            lookup = nil
            return
        }
        var updated = draft
        let suffix = updated.text[live.range.upperBound...].first
        let spacer = suffix?.isWhitespace == true ? "" : " "
        let replacement = agent.map { "@" + $0.mention + spacer } ?? ""
        let offset = updated.text.distance(from: updated.text.startIndex, to: live.range.lowerBound)
        updated.text.replaceSubrange(live.range, with: replacement)
        if let agent, let model {
            var models = updated.mentionModels ?? [:]
            models[agent] = model
            updated.mentionModels = models
        }
        draft = updated
        let afterMention = offset + replacement.count + (agent != nil && suffix == " " ? 1 : 0)
        selection = TextSelection(insertionPoint: updated.text.index(updated.text.startIndex, offsetBy: afterMention))
        lookup = nil
        focus.wrappedValue = true
    }

    private func accept(_ row: ComposerSuggestion, for token: ComposerToken) {
        if case let .reference(id, _, _) = row {
            referenceInput = draft.text
            referenceToken = token
            preview = inbox.referenceMatches(token.name, excluding: location).first { $0.id == id }
            return
        }
        var updated = draft
        guard let live = ComposerToken.tokens(in: updated.text).first(where: { $0 == token }) else { return }
        let offset = updated.text.distance(from: updated.text.startIndex, to: live.range.lowerBound)
        guard case let .skill(agent, item) = row else { return }
        let replacement = "/" + item.name + " "
        updated.text.replaceSubrange(live.range, with: replacement)
        updated.extensions[agent] = item
        draft = updated
        selection = TextSelection(insertionPoint: updated.text.index(updated.text.startIndex, offsetBy: offset + replacement.count))
        highlighted = 0
        focus.wrappedValue = true
    }
}
