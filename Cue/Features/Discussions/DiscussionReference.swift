import SwiftUI

struct DiscussionReference: Codable, Equatable, Identifiable {
    enum Scope: String, Codable, CaseIterable {
        case link, passage, conversation, live
        var sharedLabel: String {
            switch self {
            case .link: String(localized: "Shared link")
            case .passage: String(localized: "Shared excerpt")
            case .conversation: String(localized: "Shared conversation")
            case .live: String(localized: "Live for this request · Initial excerpt")
            }
        }

        var label: String {
            switch self {
            case .link: String(localized: "Link only")
            case .passage: String(localized: "Excerpt")
            case .conversation: String(localized: "Full thread")
            case .live: String(localized: "Live")
            }
        }
    }

    let location: Location
    let title: String
    let scope: Scope
    let text: String
    var sourceMessageID: Int?
    var replyAgent: Agent?
    var replyModel: String?
    var question: String?
    var deliveryTicket: String?
    var response: String?
    var followUpTicket: String?
    var followUpQuestion: String?
    var followUpResponse: String?
    var fromDiscussion: Bool?
    var askedBy: Agent?
    var id: Location { location }
}

struct ReferenceMatch: Identifiable {
    let chat: Conversation
    let title, projectName, query: String
    let message: Message?
    var id: Location { chat.id }

    /// The relay matches each quoted title to the recipient's part of a group message.
    func labeled(for references: [DiscussionReference]) -> Self {
        let taken = Set(references.filter { $0.id != id }.map(\.title))
        var label = references.first { $0.id == id }?.title ?? title
        var suffix = 2
        while taken.contains(label) {
            label = "\(title) (\(suffix))"
            suffix += 1
        }
        return Self(chat: chat, title: label, projectName: projectName, query: query, message: message)
    }

    var conversationText: String {
        chat.messages.map { $0.displayAuthor + " — " + $0.body }.joined(separator: "\n\n")
    }

    func canFollow(from destination: Location) -> Bool {
        guard case .thread(let project, _) = id else { return false }
        return project == destination.projectID && id != destination
    }

    var liveExcerpt: String {
        // Keep the preview below 1 KiB without splitting a composed character.
        chat.messages.reversed().lazy.filter {
            $0.peerRecipient == nil && $0.delegationOrigin == nil && !($0.fromUser && $0.mode?.isGroup == true)
        }.prefix(2).reversed().map { message in
            var line = message.displayAuthor + " — "
            for character in message.body {
                if line.utf8.count + character.utf8.count > 508 { return line + "…" }
                line.append(character)
            }
            return line
        }.joined(separator: "\n\n")
    }

    func suggestedScope(for destination: Location) -> DiscussionReference.Scope {
        guard let project = destination.projectID, project == id.projectID else { return .link }
        var remaining = 60_000
        for (index, message) in chat.messages.enumerated() {
            remaining -= message.displayAuthor.utf8.count + " — ".utf8.count + message.body.utf8.count
            if index > 0 { remaining -= 2 }
            if remaining < 0 { return .passage }
        }
        return .conversation
    }

    var passage: String {
        guard let message else { return "" }
        let body = message.body
        let match = query.isEmpty ? nil : body.localizedStandardRange(of: query)
        let start = match.map { body.index($0.lowerBound, offsetBy: -160, limitedBy: body.startIndex) ?? body.startIndex } ?? body.startIndex
        let end = body.index(start, offsetBy: 1200, limitedBy: body.endIndex) ?? body.endIndex
        return message.displayAuthor + " — " + (start == body.startIndex ? "" : "…") + body[start..<end] + (end == body.endIndex ? "" : "…")
    }
}

extension Inbox {
    func referenceMatches(_ search: String, excluding current: Location) -> [ReferenceMatch] {
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        var titles: [ReferenceMatch] = [], passages: [ReferenceMatch] = []
        for chat in conversations where chat.id != current && !chat.messages.isEmpty {
            let title = title(for: chat)
            let titleMatches = query.isEmpty || title.localizedStandardContains(query)
            let hit = titleMatches ? chat.messages.last : chat.messages.last { $0.body.localizedStandardContains(query) }
            guard let hit else { continue }
            let match = ReferenceMatch(chat: chat, title: title, projectName: project(for: chat.id)?.name ?? String(localized: "No project"), query: query, message: hit)
            if titleMatches { titles.append(match) } else { passages.append(match) }
        }
        return titles + passages
    }
}

struct ReferencePreview: View {
    let match: ReferenceMatch
    let canFollow: Bool
    let liveLimitReached: Bool
    let recipients: [Agent]
    let attach: (DiscussionReference) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var scope: DiscussionReference.Scope
    @State private var passage: String
    @State private var requestReply = false
    @State private var question = ""
    @State private var replyAgent: Agent

    init(match: ReferenceMatch, destination: Location, recipients: [Agent], references: [DiscussionReference] = [],
         attach: @escaping (DiscussionReference) -> Void) {
        self.match = match
        canFollow = match.canFollow(from: destination)
        liveLimitReached = references.filter { $0.scope == .live && $0.id != match.id }.count >= 3
        self.recipients = recipients
        self.attach = attach
        _scope = State(initialValue: match.suggestedScope(for: destination))
        _passage = State(initialValue: match.passage)
        let last = match.chat.messages.last(where: { $0.fromUser && $0.mode != nil })?.mode?.primary
        _replyAgent = State(initialValue: last.flatMap { ModelChoices.shared.installed.contains($0) ? $0 : nil } ?? ModelChoices.shared.installed.first ?? .claude)
    }

    var body: some View {
        let text: String = switch scope {
        case .link: ""
        case .passage: passage
        case .conversation: match.conversationText
        case .live: match.liveExcerpt
        }
        let asksForReply = requestReply && scope != .live
        let exceedsLiveLimit = scope == .live && liveLimitReached
        let tooLong = text.utf8.count > 60000
        VStack(alignment: .leading, spacing: 14) {
            Text(match.title).font(.title2.bold()).lineLimit(2)
            Text(match.projectName).font(.callout).foregroundStyle(ReviewColor.muted)
            Picker(String(localized: "Shared content"), selection: $scope) {
                ForEach(DiscussionReference.Scope.allCases.filter { $0 != .live || canFollow }, id: \.self) {
                    Text($0.label).tag($0)
                }
            }.pickerStyle(.segmented).labelsHidden()
            switch scope {
            case .link: Text(String(localized: "The recipient will receive the conversation title.")).foregroundStyle(ReviewColor.body)
            case .passage:
                TextEditor(text: $passage).font(Font(CueTypography.message)).scrollContentBackground(.hidden).padding(6)
                    .frame(height: 150).cuePanel().accessibilityLabel(String(localized: "Excerpt to share"))
            case .live where text.isEmpty:
                Text(String(localized: "Only new public messages will be shared.")).foregroundStyle(ReviewColor.body)
            case .conversation, .live:
                ScrollView {
                    Text(verbatim: text).font(Font(CueTypography.message)).lineSpacing(5)
                        .frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled).padding(10)
                }.frame(height: 150).cuePanel()
            }
            Divider()
            if exceedsLiveLimit {
                Text(String(localized: "You can follow up to 3 conversations. Remove a live reference or choose another sharing option."))
                    .font(.callout).foregroundStyle(ReviewColor.body).fixedSize(horizontal: false, vertical: true)
            } else if scope == .live {
                Text(String(localized: "Active agents can use up to 3 short updates per run across all live references. Updates use context and stop when the run ends."))
                    .font(.callout).foregroundStyle(ReviewColor.body).fixedSize(horizontal: false, vertical: true)
            } else {
                Toggle(String(localized: "Request a reply from this conversation"), isOn: $requestReply)
            }
            if asksForReply {
                HStack {
                    Picker(String(localized: "Reply with"), selection: $replyAgent) {
                        ForEach(ModelChoices.shared.installed) { AgentIdentityLabel($0).tag($0) }
                    }.fixedSize()
                }
                TextField(String(localized: "Question for this conversation (defaults to your message)"), text: $question, axis: .vertical)
                    .lineLimit(1...4).textFieldStyle(.roundedBorder)
                Text(String(localized: "This conversation will receive your question and the original conversation title. Its reply will appear here. The agent can ask a clarifying question before preparing the summary."))
                    .font(.callout).foregroundStyle(ReviewColor.muted)
            }
            if tooLong { Text(String(localized: "This text is too long. Choose a shorter excerpt.")).foregroundStyle(ReviewColor.muted) }
            HStack {
                ViewThatFits(in: .horizontal) {
                    HStack { ForEach(recipients) { AgentIdentityLabel($0).font(.callout) } }
                    Text(String(localized: "\(recipients.count) recipients")).cueTooltip(recipients.map(\.rawValue).joined(separator: ", "))
                }.foregroundStyle(ReviewColor.muted)
                Spacer()
                Button(String(localized: "Cancel")) { dismiss() }.keyboardShortcut(.cancelAction)
                Button(String(localized: "Attach")) {
                    attach(DiscussionReference(location: match.id, title: match.title, scope: scope, text: text,
                                               sourceMessageID: scope == .live ? match.chat.messages.last?.id : match.chat.messages.first?.id,
                                               replyAgent: asksForReply ? replyAgent : nil,
                                               question: asksForReply ? question.trimmingCharacters(in: .whitespacesAndNewlines) : nil))
                    dismiss()
                }.buttonStyle(CuePrimaryAction()).keyboardShortcut(.defaultAction)
                    .disabled(tooLong || exceedsLiveLimit || (asksForReply && !ModelChoices.shared.installed.contains(replyAgent))
                              || (scope == .passage && text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty))
            }
        }.padding(20).frame(width: 475).background(ReviewColor.panel).foregroundStyle(ReviewColor.text)
        .cueTooltips()
    }
}
