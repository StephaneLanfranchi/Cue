import SwiftUI

struct Transcript: View {
    let conversation: Conversation
    let project: Project
    let mailbox: Mailbox

    let inbox: Inbox?
    let archive: NotificationDestination?
    let openReference: (Location) -> Void

    init(conversation: Conversation, project: Project, mailbox: Mailbox, inbox: Inbox? = nil, archive: NotificationDestination? = nil, openReference: @escaping (Location) -> Void) {
        self.inbox = inbox
        self.archive = archive
        self.openReference = openReference
        self.conversation = conversation
        self.project = project
        self.mailbox = mailbox
    }

    @State private var activities: [Int: [InlineActivity]] = [:]
    @State private var publicationRetries: [Int: PublicationRetry] = [:]
    @State private var skillRuns: [Int: [SkillRun]] = [:]
    @State private var reportError: String?
    private struct ActivityLoad: Equatable {
        let lastMessage: Int?
        let destinationID: UUID?
    }
    @State private var loadedDestinationID: UUID?
    @State private var openedNotification: UUID?
    private var destination: NotificationDestination? {
        guard let target = archive ?? inbox?.notificationDestination, target.location == conversation.id else { return nil }
        return target
    }

    private func visibility(_ passage: NotificationPassage, _ visible: Bool) {
        guard let inbox, archive == nil else { return }
        if visible { inbox.visiblePassages.insert(passage) }
        else { inbox.visiblePassages.remove(passage) }
    }

    private func reveal(_ proxy: ScrollViewProxy) {
        guard let target = destination, loadedDestinationID == target.id, target.id != openedNotification else { return }
        if let turn = target.passage.turn {
            if activities.values.joined().contains(where: { $0.containsQuestion(turn) }) {
                proxy.scrollTo(turn, anchor: .top)
            } else {
                proxy.scrollTo(target.passage.message, anchor: .top)
                inbox?.notificationError = String(localized: "The question is unavailable. Showing its original request.")
            }
        } else {
            proxy.scrollTo(target.passage.message, anchor: .top)
        }
        openedNotification = target.id
    }

    private var firstMessagesOfDay: Set<Int> {
        var ids = Set<Int>()
        var previous: Date?
        let calendar = Calendar.current
        for message in conversation.messages {
            if previous.map({ calendar.isDate($0, inSameDayAs: message.date) }) != true {
                ids.insert(message.id)
            }
            previous = message.date
        }
        return ids
    }

    private var latestQuestion: String? {
        guard let request = conversation.messages.last(where: { $0.fromUser && $0.parent == nil }) else { return nil }
        return activities[request.id]?.compactMap(\.pendingQuestionID).last
    }

    /// Keep a pending question visible below any sibling agent's published answer.
    private var activitiesByAnchor: [Int: [InlineActivity]] {
        var anchors: [Int: Int] = [:]
        for message in conversation.messages {
            if message.fromUser && message.mode?.isGroup == true { anchors[message.id] = message.id }
            if let parent = message.parent, anchors[parent] != nil { anchors[parent] = message.id }
        }
        var result: [Int: [InlineActivity]] = [:]
        for (request, turns) in activities {
            for turn in turns where turn.hasQuestions {
                let anchor = turn.isActive ? anchors[request] ?? request : request
                result[anchor, default: []].append(turn)
            }
        }
        return result
    }

    private var repliesByRequest: [Int: [Message]] {
        var roots: [Int: Int] = [:]
        var replies: [Int: [Message]] = [:]
        for message in conversation.messages {
            if let parent = message.parent, let root = roots[parent] {
                roots[message.id] = root
                replies[root, default: []].append(message)
            } else if message.fromUser && message.parent == nil {
                roots[message.id] = message.id
            }
        }
        return replies
    }

    private func skillAnchors(replies: [Int: [Message]]) -> [Int: [SkillRun]] {
        var anchors: [Int: [SkillRun]] = [:]
        for (request, runs) in skillRuns {
            for run in runs {
                let parent = run.parentMessageID ?? request
                let reply = replies[request]?.first {
                    $0.parent == parent && $0.author == run.agent && $0.peerRecipient == nil
                }
                let anchor = run.status == "completed" ? reply?.id ?? request : request
                anchors[anchor, default: []].append(run)
            }
        }
        return anchors
    }

    var body: some View {
        let datedMessages = firstMessagesOfDay
        let visibleActivities = activitiesByAnchor
        let replies = repliesByRequest
        let visibleSkills = skillAnchors(replies: replies)
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 32) {
                    ForEach(conversation.messages) { message in
                        VStack(alignment: .leading, spacing: 12) {
                            TranscriptMessageRow(message: message, directory: project.directory, archived: archive != nil,
                                                 showsDate: datedMessages.contains(message.id), openReference: openReference)
                            .onScrollVisibilityChange(threshold: 0.01) { visibility(.init(message: message.id), $0) }
                            .onDisappear { visibility(.init(message: message.id), false) }
                            if message.fromUser, message.parent == nil, let mode = message.mode {
                                InlineActivitySummary(activities: activities[message.id] ?? [], mode: mode,
                                                      prerequisites: message.prerequisites, replies: replies[message.id] ?? [],
                                                      publicationRetry: publicationRetries[message.id])
                            }
                            ForEach(visibleActivities[message.id] ?? []) { activity in
                                InlineActivityQuestions(activity: activity, readOnly: archive != nil, visibilityChanged: { turn, visible in
                                    visibility(.init(message: activity.requestID, turn: turn), visible)
                                }) { turn, option, answer in
                                    try await mailbox.command("--answer-question", values: [
                                        "project": project.directory, "request": String(activity.requestID), "thread": message.thread,
                                        "turn": turn, "option": option, "text": answer
                                    ])
                                }
                            }
                            ForEach(archive == nil ? visibleSkills[message.id] ?? [] : []) { run in
                                SkillReportView(run: run, directory: project.directory, showsAgent: message.fromUser)
                            }
                        }.id(message.id)
                    }
                    if let reportError { Text(reportError).font(.caption).foregroundStyle(.secondary) }
                    if conversation.pendingRequest(where: { !$0.fromUser || $0.mode == nil }) != nil {
                        Label(String(localized: "Waiting for a reply"), tabler: "clock", size: 14).font(.caption).foregroundStyle(.secondary)
                    }
                }.frame(maxWidth: skillRuns.values.joined().contains(where: \.usesWalkthrough) ? 836 : 680, alignment: .leading).padding(.horizontal, 24).padding(.vertical, 26).frame(maxWidth: .infinity)
            }
            .task(id: ActivityLoad(lastMessage: conversation.messages.last?.id, destinationID: destination?.id)) {
                let requestedID = destination?.id
                let roots = conversation.messages.filter { $0.fromUser && $0.parent == nil }
                let requests = roots.map(\.id)
                guard !requests.isEmpty else {
                    loadedDestinationID = requestedID
                    return
                }
                repeat {
                    var trackingError: String?
                    do {
                        let retries = try await PublicationRetry.load(project: project, requests: roots, replies: replies)
                        try Task.checkCancellation()
                        publicationRetries = retries
                    } catch {
                        guard !Task.isCancelled else { return }
                        trackingError = String(localized: "Publication details are unavailable.")
                    }
                    do {
                        let latest = try await InlineActivity.load(project: project, requests: requests)
                        try Task.checkCancellation()
                        activities = latest
                        let runs = archive == nil ? try await SkillRun.load(project: project, requests: requests) : []
                        try Task.checkCancellation()
                        skillRuns = Dictionary(grouping: runs, by: \.requestID)
                    } catch {
                        guard !Task.isCancelled else { return }
                        trackingError = trackingError ?? String(localized: "Skill activity is unavailable.")
                    }
                    reportError = trackingError
                    loadedDestinationID = requestedID
                    guard conversation.pending else { return }
                    do { try await Task.sleep(for: .seconds(2)) } catch { return }
                } while !Task.isCancelled
            }
            .onChange(of: destination?.id, initial: true) { _, _ in reveal(proxy) }
            .onChange(of: loadedDestinationID) { _, _ in
                reveal(proxy)
                if archive == nil, let target = destination, target.id == openedNotification {
                    inbox?.notificationDestination = nil
                }
            }
            .onChange(of: conversation.messages.last?.id, initial: true) { old, id in
                if destination == nil || (old != nil && openedNotification == destination?.id && archive == nil) {
                    proxy.scrollTo(id, anchor: .bottom)
                }
            }
            .onChange(of: latestQuestion) { _, id in
                if let id, destination == nil { proxy.scrollTo(id, anchor: .center) }
            }
        }
    }
}

private struct TranscriptMessageRow: View {
    let message: Message
    let directory: String
    let archived: Bool
    let showsDate: Bool
    let openReference: (Location) -> Void
    @State private var hovering = false
    @FocusState private var copyFocused: Bool

    private var referenceOrigin: String? {
        message.references.first(where: { $0.fromDiscussion == true }).map {
            ($0.askedBy?.rawValue ?? String(localized: "Request")) + " · " + $0.title
        }
    }

    private var timestamp: Text {
        Text(message.date.formatted(date: showsDate ? .abbreviated : .omitted, time: .shortened))
    }

    var body: some View {
        if message.fromUser {
            VStack(alignment: .trailing, spacing: 4) {
                VStack(alignment: .leading, spacing: 7) {
                    if let referenceOrigin {
                        Text(referenceOrigin).font(.subheadline.bold())
                    }
                    content
                }
                .padding(.horizontal, 15).padding(.top, 12).padding(.bottom, 14)
                .background(ReviewColor.button, in: UnevenRoundedRectangle(
                    topLeadingRadius: 15, bottomLeadingRadius: 15, bottomTrailingRadius: 4, topTrailingRadius: 15))

                HStack(spacing: 4) {
                    timestamp
                        .font(.caption.monospacedDigit()).foregroundStyle(ReviewColor.muted)
                        .accessibilityHidden(true)
                    if !archived {
                        TranscriptCopyButton(title: String(localized: "Copy Message"), text: message.body)
                            .labelStyle(.iconOnly)
                            .focused($copyFocused)
                    }
                }
                .padding(.trailing, 4)
                .opacity(hovering || copyFocused ? 1 : 0)
            }
            .contentShape(Rectangle())
            .onHover { hovering = $0 }
            .accessibilityElement(children: .contain)
            .accessibilityLabel(String(localized: "Message from \(message.displayAuthor)"))
            .accessibilityValue(message.date.formatted(date: .complete, time: .shortened))
            .containerRelativeFrame(.horizontal, alignment: .trailing) { width, _ in
                // The reading column has 24 pt margins and a 680 pt maximum width.
                min(680, max(0, width - 48)) * 0.9
            }
            .frame(maxWidth: .infinity, alignment: .trailing)
        } else {
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .firstTextBaseline, spacing: 9) {
                    if let author = Agent(rawValue: message.author) {
                        HStack(spacing: 7) {
                            AgentIcon(author, size: 17)
                            Text(author.rawValue).font(.subheadline.bold()).foregroundStyle(ReviewColor.text)
                            if let peer = message.peerRecipient {
                                Text(String(localized: "to \(peer.rawValue)")).font(.subheadline).foregroundStyle(ReviewColor.muted)
                            }
                        }.accessibilityElement(children: .combine)
                    } else {
                        Text(referenceOrigin ?? message.displayAuthor).font(.subheadline.bold())
                    }
                    timestamp
                        .font(.caption.monospacedDigit()).foregroundStyle(ReviewColor.muted)
                        .help(message.date.formatted(date: .complete, time: .shortened))
                        .accessibilityLabel(message.date.formatted(date: .complete, time: .shortened))
                }
                content
            }
            .frame(maxWidth: 680, alignment: .leading)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    @ViewBuilder private var content: some View {
        if archived {
            Text(verbatim: message.body).textSelection(.enabled)
        } else {
            MessageBody(text: message.body, accessibilityName: String(localized: "Message from \(message.displayAuthor)"),
                        directory: directory)
                .environment(\.messageSkills, message.skillNames)
                .environment(\.messageRecipients, message.fromUser ? message.mode?.recipients ?? [] : [])
            ForEach(message.references) { ref in
                Button { openReference(ref.id) } label: {
                    Label(ref.title, tabler: "external-link", size: 14).lineLimit(2)
                }.buttonStyle(.link).help(String(localized: "Open referenced conversation"))
                if let agent = ref.replyAgent {
                    if let response = ref.response {
                        DisclosureGroup {
                            Text(verbatim: response).textSelection(.enabled).font(.callout)
                        } label: { AgentIdentityLabel(agent, title: String(localized: "Reply from \(agent.rawValue)")) }
                    } else {
                        AgentIdentityLabel(agent, title: String(localized: "Waiting for a reply from \(agent.rawValue)"))
                            .font(.caption).foregroundStyle(ReviewColor.muted)
                    }
                }
                if let question = ref.followUpQuestion {
                    DisclosureGroup(String(localized: "Clarifying question")) {
                        VStack(alignment: .leading, spacing: 6) {
                            Text(verbatim: question)
                            Text(verbatim: ref.followUpResponse ?? String(localized: "Waiting for a reply"))
                                .foregroundStyle(ReviewColor.muted)
                        }.textSelection(.enabled).font(.callout)
                    }
                }
                if !ref.text.isEmpty {
                    DisclosureGroup(ref.scope.sharedLabel) {
                        Text(verbatim: ref.text).textSelection(.enabled).font(.callout)
                    }.font(.caption)
                }
            }
        }
        if message.readerConfirmed, let mode = message.mode, mode.wasAddressedDirectly, message.parent != nil {
            AgentIdentityLabel(mode.primary.other, title: String(localized: "Read by \(mode.primary.other.rawValue)"))
                .font(.caption).foregroundStyle(.secondary)
        }
    }
}
