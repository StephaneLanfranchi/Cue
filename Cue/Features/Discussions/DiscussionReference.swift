import SwiftUI

struct DiscussionReference: Codable, Equatable, Identifiable {
    enum Scope: String, Codable, CaseIterable {
        case link, passage, conversation
        var sharedLabel: String {
            switch self {
            case .link: String(localized: "Shared link")
            case .passage: String(localized: "Shared excerpt")
            case .conversation: String(localized: "Shared conversation")
            }
        }

        var label: String {
            switch self {
            case .link: String(localized: "Link only")
            case .passage: String(localized: "Excerpt")
            case .conversation: String(localized: "Entire conversation")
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

    func suggestedScope(for destination: Location) -> DiscussionReference.Scope {
        guard let project = destination.projectID, project == id.projectID else { return .link }
        return conversationText.utf8.count <= 60_000 ? .conversation : .passage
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
    let recipients: [Agent]
    let attach: (DiscussionReference) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var scope: DiscussionReference.Scope
    @State private var passage: String
    @State private var requestReply = false
    @State private var question = ""
    @State private var replyAgent: Agent

    init(match: ReferenceMatch, destination: Location, recipients: [Agent], attach: @escaping (DiscussionReference) -> Void) {
        self.match = match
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
        }
        let tooLong = text.utf8.count > 60000
        VStack(alignment: .leading, spacing: 14) {
            Text(match.title).font(.title2.bold()).lineLimit(2)
            Text(match.projectName).font(.callout).foregroundStyle(ReviewColor.muted)
            Picker(String(localized: "Shared content"), selection: $scope) {
                ForEach(DiscussionReference.Scope.allCases, id: \.self) { Text($0.label).tag($0) }
            }.pickerStyle(.segmented).labelsHidden()
            switch scope {
            case .link: Text(String(localized: "The recipient will receive the conversation title.")).foregroundStyle(ReviewColor.body)
            case .passage:
                TextEditor(text: $passage).font(Font(CueTypography.message)).scrollContentBackground(.hidden).padding(6)
                    .frame(height: 150).cuePanel().accessibilityLabel(String(localized: "Excerpt to share"))
            case .conversation:
                ScrollView { Text(verbatim: text).font(Font(CueTypography.message)).lineSpacing(5).frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled).padding(10) }
                    .frame(height: 150).cuePanel()
            }
            Divider()
            Toggle(String(localized: "Request a reply from this conversation"), isOn: $requestReply)
            if requestReply {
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
                                               sourceMessageID: match.chat.messages.first?.id, replyAgent: requestReply ? replyAgent : nil,
                                               question: requestReply ? question.trimmingCharacters(in: .whitespacesAndNewlines) : nil))
                    dismiss()
                }.buttonStyle(CuePrimaryAction()).keyboardShortcut(.defaultAction).disabled(tooLong || (requestReply && !ModelChoices.shared.installed.contains(replyAgent)) || (scope == .passage && text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty))
            }
        }.padding(20).frame(width: 475).background(ReviewColor.panel).foregroundStyle(ReviewColor.text)
        .cueTooltips()
    }
}
