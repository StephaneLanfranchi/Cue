import SwiftUI

struct Transcript: View {
    let conversation: Conversation
    let project: Project
    let mailbox: Mailbox
    @State private var opinions: OpinionThread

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
        _opinions = State(initialValue: OpinionThread(project: project.directory, thread: conversation.messages.first?.thread ?? conversation.id.pinKey))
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

    var body: some View {
        let datedMessages = firstMessagesOfDay
        let visibleActivities = activitiesByAnchor
        let replies = repliesByRequest
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 32) {
                    ForEach(conversation.messages) { message in
                        VStack(alignment: .leading, spacing: 12) {
                            HStack {
                                if message.fromUser { Spacer(minLength: 36) }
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
                                            Text(message.references.first(where: { $0.fromDiscussion == true }).map {
                                                ($0.askedBy?.rawValue ?? String(localized: "Request")) + " · " + $0.title
                                            } ?? message.displayAuthor).font(.subheadline.bold())
                                        }
                                        Text(message.date.formatted(date: datedMessages.contains(message.id) ? .abbreviated : .omitted, time: .shortened))
                                            .font(.caption.monospacedDigit()).foregroundStyle(ReviewColor.muted)
                                            .help(message.date.formatted(date: .complete, time: .shortened))
                                            .accessibilityLabel(message.date.formatted(date: .complete, time: .shortened))
                                    }
                                    if archive != nil {
                                        Text(verbatim: message.body).textSelection(.enabled)
                                    } else {
                                        MessageBody(source: message.opinionSource, directory: project.directory)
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
                                        OpinionAction(source: message.opinionSource,
                                                      copyButton: .init(title: String(localized: "Copy Message"), text: message.body))
                                    }
                                    if message.readerConfirmed, let mode = message.mode, mode.wasAddressedDirectly, message.parent != nil {
                                        AgentIdentityLabel(mode.primary.other, title: String(localized: "Read by \(mode.primary.other.rawValue)"))
                                            .font(.caption).foregroundStyle(.secondary)
                                    }
                                }.padding(message.fromUser ? 15 : 0)
                                    .background { if message.fromUser { RoundedRectangle(cornerRadius: 12).fill(.quaternary.opacity(0.4)) } }
                                if !message.fromUser { Spacer(minLength: 0) }
                            }
                            .frame(maxWidth: 680, alignment: .leading)
                            .frame(maxWidth: .infinity, alignment: message.fromUser ? .trailing : .leading)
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
                            ForEach(archive == nil ? skillRuns[message.id] ?? [] : []) { run in
                                SkillReportView(run: run, directory: project.directory)
                            }
                        }.id(message.id)
                    }
                    if let error = opinions.loadError { Text(error).font(.caption).foregroundStyle(.secondary) }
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
        .environment(\.opinionThread, opinions)
        .task(id: opinions.revision) { await opinions.observe() }
        .sheet(item: Bindable(opinions).preview) { source in
            OpinionPreview(source: source, thread: opinions)
        }
    }
}
