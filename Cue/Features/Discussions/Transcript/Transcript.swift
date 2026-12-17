import SwiftUI

/// Keep internal mail out of the count of replies owed to the user.
struct TranscriptDelivery {
    var replies: [Int: [Message]] = [:]
    var exchanges: [Int: [Message]] = [:]
    var summaries: [Int: Message] = [:]
    var pending: [Message] = []
    var delayedReplies: [Int: Message] = [:]
    var continuations = Set<Int>()

    init(_ messages: [Message]) {
        var roots: [Int: Int] = [:]
        var origins: [Int: Int] = [:]
        var previous: Message?
        for message in messages {
            if let previous, !message.fromUser, message.author == previous.author,
               let parent = message.parent, parent == previous.parent,
               message.peerRecipient == nil, previous.peerRecipient == nil,
               message.references.isEmpty, previous.references.isEmpty,
               previous.peerFailure == nil, message.peerFailure == nil,
               Calendar.current.isDate(message.date, equalTo: previous.date, toGranularity: .minute) {
                continuations.insert(message.id)
            }
            previous = message
            if let origin = message.delegationOrigin {
                origins[message.id] = origin
                exchanges[origin, default: []].append(message)
            } else if let parent = message.parent, let origin = origins[parent] {
                exchanges[origin, default: []].append(message)
            } else if let parent = message.parent, let root = roots[parent] {
                roots[message.id] = root
                replies[root, default: []].append(message)
            } else if message.parent == nil {
                roots[message.id] = message.id
            }
        }
        var nextRequest: Int?
        for request in messages.reversed() where request.fromUser && request.parent == nil {
            guard let mode = request.mode else { continue }
            if let nextRequest {
                for reply in replies[request.id] ?? [] where reply.id > nextRequest {
                    delayedReplies[reply.id] = request
                }
            }
            nextRequest = request.id
            // The answer itself confirms delivery. Keep a separate strip only while work is pending.
            guard (replies[request.id]?.count ?? 0) < mode.replies else { continue }
            pending.append(request)
            let anchor = exchanges[request.id]?.last ?? replies[request.id]?.last ?? request
            summaries[anchor.id] = request
        }
        pending.reverse()
    }
}

struct Transcript: View {
    let conversation: Conversation
    let project: Project
    let mailbox: Mailbox

    let inbox: Inbox?
    let archive: NotificationDestination?
    let openReference: (Location) -> Void

    init(conversation: Conversation, project: Project, mailbox: Mailbox, inbox: Inbox? = nil, archive: NotificationDestination? = nil,
         firstSend: Bool = false, openReference: @escaping (Location) -> Void) {
        self.inbox = inbox
        self.archive = archive
        self.openReference = openReference
        self.conversation = conversation
        _initialLastID = State(initialValue: firstSend ? nil : conversation.messages.last?.id)
        self.project = project
        self.mailbox = mailbox
    }

    @State private var activities: [Int: [InlineActivity]] = [:]
    @State private var deliveries: [Int: PendingDelivery] = [:]
    @State private var initialLastID: Int?
    @State private var skillRuns: [Int: [SkillRun]] = [:]
    @State private var reportError: String?
    @Namespace private var endOfThread
    @Namespace private var column
    @State private var position = ScrollPosition()
    @State private var readingOffset: CGFloat = 0
    @State private var scrollPhase: ScrollPhase = .idle
    @State private var nearEnd = true
    @State private var hasNewMessages = false
    private var followsReplies: Bool {
        nearEnd && scrollPhase != .interacting && scrollPhase != .decelerating
    }
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private struct ActivityLoad: Equatable {
        let lastMessage: Int?
        let destinationID: UUID?
    }
    @State private var loadedDestinationID: UUID?
    @State private var openedNotification: UUID?
    private struct QuestionTarget: Equatable {
        let turn: String
        let anchor: UnitPoint
    }
    @State private var questionToReveal: QuestionTarget?
    private var destination: NotificationDestination? {
        guard let target = archive ?? inbox?.notificationDestination, target.location == conversation.id else { return nil }
        return target
    }

    private func visibility(_ passage: NotificationPassage, _ visible: Bool) {
        guard let inbox, archive == nil else { return }
        if visible { inbox.visiblePassages.insert(passage) }
        else { inbox.visiblePassages.remove(passage) }
    }

    // A lazy stack knows the message ID before it creates the question nested inside it.
    @discardableResult
    private func revealQuestion(_ turn: String, anchor: UnitPoint, with proxy: ScrollViewProxy) -> Bool {
        guard let row = activitiesByAnchor.first(where: { $0.value.contains { $0.containsQuestion(turn) } }) else { return false }
        questionToReveal = QuestionTarget(turn: turn, anchor: anchor)
        proxy.scrollTo(row.key, anchor: anchor)
        return true
    }

    private func reveal(_ proxy: ScrollViewProxy) {
        guard let target = destination, loadedDestinationID == target.id, target.id != openedNotification else { return }
        if let turn = target.passage.turn {
            if !revealQuestion(turn, anchor: .top, with: proxy) {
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

    @ViewBuilder private func backgroundWork(_ delivery: TranscriptDelivery, proxy: ScrollViewProxy) -> some View {
        let earlier = delivery.pending.filter { $0.id != conversation.messages.last?.id }
        if archive == nil && !earlier.isEmpty {
            VStack(alignment: .leading, spacing: 0) {
                Divider()
                ScrollView(.horizontal) {
                    HStack(spacing: 12) {
                        ForEach(earlier) { request in
                            let turns = activities[request.id] ?? []
                            let question = turns.first { $0.pendingQuestionID != nil }
                            let active = turns.last { $0.status == "running" }
                            let retry = deliveries[request.id]?.retry
                            let agent = question?.agent ?? active?.agent ?? retry?.agent.rawValue ?? request.mode?.primary.rawValue ?? ""
                            let status = question != nil ? "blocked" : retry != nil ? "retry" : active?.status ?? "pending"
                            Button {
                                if let id = question?.pendingQuestionID { revealQuestion(id, anchor: .center, with: proxy) }
                                else { proxy.scrollTo(request.id, anchor: .top) }
                            } label: {
                                HStack(spacing: 6) {
                                    AgentIdentityLabel(source: agent, size: 14)
                                    TablerIcon(activityIcon(status), size: 14)
                                    if question == nil, retry == nil, deliveries[request.id]?.readOnly == true {
                                        Text("Read-only")
                                    } else if question == nil, retry == nil, deliveries[request.id]?.queued == true {
                                        Text("Queued")
                                    } else {
                                        Text(activityStatus(status))
                                    }
                                    Text(request.subject).foregroundStyle(ReviewColor.muted).lineLimit(1).frame(maxWidth: 150)
                                }
                                .font(.callout).padding(.horizontal, 6).frame(minHeight: 32)
                                .foregroundStyle(question == nil ? ReviewColor.body : ReviewColor.saffron)
                            }
                            .buttonStyle(WorkspaceRowStyle()).cueTooltip(request.body)
                        }
                    }.padding(.horizontal, 16)
                }.fixedSize(horizontal: false, vertical: true)
            }.background(Color("DiscussionSurface"))
        }
    }

    var body: some View {
        let datedMessages = firstMessagesOfDay
        let visibleActivities = activitiesByAnchor
        let delivery = TranscriptDelivery(conversation.messages)
        let replies = delivery.replies
        let visibleSkills = skillAnchors(replies: replies)
        let history = Dictionary(uniqueKeysWithValues: activities.values.joined().map { ($0.id, $0) })
        let messageSpacing = CueMetrics.rowSpacing
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: messageSpacing) {
                    ForEach(conversation.messages) { message in
                        VStack(alignment: .leading, spacing: 12) {
                            if let request = delivery.delayedReplies[message.id] {
                                Button { proxy.scrollTo(request.id, anchor: .top) } label: {
                                    Label(String(localized: "In reply to “\(request.subject)”"), tabler: "messages", size: 14)
                                        .font(.callout).foregroundStyle(ReviewColor.muted).lineLimit(1)
                                }.buttonStyle(.plain).cueTooltip(request.body)
                            }
                            TranscriptMessageRow(message: message, directory: project.directory, archived: archive != nil,
                                                 showsDate: datedMessages.contains(message.id),
                                                 continuesReply: delivery.continuations.contains(message.id)
                                                    && delivery.delayedReplies[message.id] == nil,
                                                 activity: message.parent.flatMap { history[.init(parent: $0, agent: message.author)] },
                                                 openReference: openReference)
                            .onScrollVisibilityChange(threshold: 0.01) { visibility(.init(message: message.id), $0) }
                            .onDisappear { visibility(.init(message: message.id), false) }
                            if let failure = message.peerFailure {
                                Label(failure, tabler: "alert-circle", size: 14)
                                    .font(.callout).foregroundStyle(.red).textSelection(.enabled)
                            } else if let peer = message.peerRecipient, message.parent == nil,
                                      message.delegationOrigin == nil, replies[message.id, default: []].isEmpty {
                                InlineActivitySummary(activities: activities[message.id] ?? [],
                                                      mode: ChatMode(addressing: peer),
                                                      prerequisites: [:], replies: replies[message.id] ?? [], requestedAt: message.date)
                            }
                            if let request = delivery.summaries[message.id], let mode = request.mode {
                                let mail = delivery.exchanges[request.id] ?? []
                                let turns = (activities[request.id] ?? []) + mail.flatMap { activities[$0.id] ?? [] }
                                InlineActivitySummary(activities: turns, mode: mode, prerequisites: request.prerequisites,
                                                      replies: replies[request.id] ?? [], delivery: deliveries[request.id],
                                                      deliveryOrder: request.progressOrder,
                                                      exchanges: mail, requestedAt: request.date)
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
                                .onChange(of: questionToReveal, initial: true) { _, target in
                                    guard let target, activity.containsQuestion(target.turn) else { return }
                                    proxy.scrollTo(target.turn, anchor: target.anchor)
                                    questionToReveal = nil
                                }
                            }
                            ForEach(archive == nil ? visibleSkills[message.id] ?? [] : []) { run in
                                SkillReportView(run: run, directory: project.directory, showsAgent: message.fromUser)
                            }
                        }
                        .modifier(CueEntrance(enabled: message.id > (initialLastID ?? 0)
                            && message.id == conversation.messages.last?.id && (followsReplies || message.fromUser)
                            && destination == nil && archive == nil, rise: message.fromUser ? 5 : 2))
                        .padding(.top, message.fromUser && message.id != conversation.messages.first?.id ? 14 : 0)
                        .onGeometryChange(for: CGRect.self) { $0.frame(in: .named(column)) } action: { old, new in
                            // When a pending strip above the viewport disappears, keep the same line in view.
                            guard scrollPhase == .idle, !nearEnd, destination == nil, new.minY < old.minY,
                                  old.minY <= readingOffset, readingOffset < old.maxY + messageSpacing else { return }
                            position.scrollTo(y: readingOffset + new.minY - old.minY)
                        }
                        .id(message.id)
                    }
                    if let reportError { Label(reportError, tabler: "alert-circle", size: 14).font(.callout).foregroundStyle(ReviewColor.saffron) }
                    if conversation.pendingRequest(where: { $0.peerRecipient == nil && (!$0.fromUser || $0.mode == nil) }) != nil {
                        Label(String(localized: "Waiting for a reply"), tabler: "clock", size: 14).font(.caption).foregroundStyle(ReviewColor.muted)
                    }
                }
                .frame(maxWidth: skillRuns.values.joined().contains(where: \.usesWalkthrough) ? 836 : 680, alignment: .leading)
                .padding(.horizontal, 24).padding(.vertical, 26)
                .frame(maxWidth: .infinity)
                .coordinateSpace(name: column)
                .background(alignment: .bottom) {
                    Color.clear.frame(height: 1).id(endOfThread)
                }
            }
            .scrollPosition($position)
            .onScrollPhaseChange { _, phase in scrollPhase = phase }
            .onScrollGeometryChange(for: CGFloat.self) { $0.visibleRect.minY } action: { _, y in
                readingOffset = y
            }
            .onScrollGeometryChange(for: Bool.self) { geometry in
                // Allow small layout adjustments, but release following on a short upward scroll.
                geometry.contentSize.height - geometry.visibleRect.maxY < messageSpacing
            } action: { _, visible in
                nearEnd = visible
                if visible { hasNewMessages = false }
            }
            .overlay(alignment: .bottomTrailing) {
                ZStack(alignment: .trailing) {
                    if !nearEnd, !conversation.messages.isEmpty {
                        Button {
                            withAnimation(reduceMotion ? nil : CueMotion.panel) {
                                proxy.scrollTo(endOfThread, anchor: .bottom)
                            }
                        } label: {
                            HStack(spacing: 5) {
                                if hasNewMessages { Text("New messages").font(.callout.weight(.medium)) }
                                TablerIcon("chevron-down", size: 16)
                            }
                            .padding(.horizontal, 10).frame(height: 34)
                            .foregroundStyle(hasNewMessages ? ReviewColor.onSaffron : ReviewColor.text)
                            .background(hasNewMessages ? ReviewColor.saffron : ReviewColor.button, in: Capsule())
                            .overlay { Capsule().strokeBorder(hasNewMessages ? .clear : ReviewColor.buttonEdge) }
                        }
                        .buttonStyle(WorkspaceRowStyle()).clipShape(Capsule())
                        .cueTooltip(String(localized: "Jump to the latest message"))
                        .accessibilityLabel(hasNewMessages ? String(localized: "New messages") : String(localized: "Latest messages"))
                        .padding(.trailing, 20).padding(.bottom, 12)
                        .transition(.opacity)
                    }
                }
                .animation(reduceMotion ? nil : CueMotion.feedback, value: nearEnd)
                .animation(reduceMotion ? nil : CueMotion.status, value: hasNewMessages)
            }
            .safeAreaInset(edge: .bottom, spacing: 0) { backgroundWork(delivery, proxy: proxy) }
            .task(id: ActivityLoad(lastMessage: conversation.messages.last?.id, destinationID: destination?.id)) {
                let requestedID = destination?.id
                let roots = conversation.messages.filter { $0.fromUser && $0.parent == nil }
                let requests = roots.map(\.id) + conversation.messages.filter { $0.peerRecipient != nil && $0.parent == nil }.map(\.id)
                guard !requests.isEmpty else {
                    loadedDestinationID = requestedID
                    return
                }
                repeat {
                    var trackingError: String?
                    do {
                        let pending = try await PendingDelivery.load(project: project, requests: roots, replies: replies)
                        try Task.checkCancellation()
                        deliveries = pending
                    } catch {
                        guard !Task.isCancelled else { return }
                        trackingError = String(localized: "Publication details are unavailable.")
                    }
                    do {
                        let latest = try await InlineActivity.load(project: project, requests: requests)
                        try Task.checkCancellation()
                        activities = latest
                        let runs = archive == nil ? try await SkillRun.load(project: project, requests: roots.map(\.id)) : []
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
            // Capture the position before the new row changes the scroll geometry.
            .onChange(of: conversation.messages.last?.id, initial: true) { [followsReplies] old, id in
                guard let id, destination == nil || (old != nil && openedNotification == destination?.id && archive == nil) else { return }
                // With initial delivery SwiftUI passes the same value as old and new.
                let opening = old == id || old == nil
                let outgoing = conversation.messages.last?.fromUser == true
                guard opening || outgoing || followsReplies else {
                    hasNewMessages = true
                    return
                }
                if opening || outgoing {
                    let animate = !opening && followsReplies && !reduceMotion && destination == nil
                    withAnimation(animate ? CueMotion.reveal : nil) {
                        proxy.scrollTo(endOfThread, anchor: .bottom)
                    }
                } else {
                    // Animate the reply itself. An animated scroll can reclaim the viewport mid-gesture.
                    proxy.scrollTo(id, anchor: .top)
                }
            }
            .onChange(of: latestQuestion) { [followsReplies] _, id in
                guard let id, destination == nil else { return }
                if followsReplies { revealQuestion(id, anchor: .center, with: proxy) }
                else { hasNewMessages = true }
            }
        }
    }
}

private struct TranscriptMessageRow: View {
    let message: Message
    let directory: String
    let archived: Bool
    let showsDate: Bool
    let continuesReply: Bool
    let activity: InlineActivity?
    @State private var showsHistory = false
    let openReference: (Location) -> Void
    @State private var hovering = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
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
            VStack(alignment: .trailing, spacing: 0) {
                VStack(alignment: .leading, spacing: 7) {
                    if message.isTask, let owner = message.mode?.primary {
                        AgentIdentityLabel(owner, title: String(localized: "Task for \(owner.rawValue)"))
                            .font(.callout.weight(.medium)).foregroundStyle(ReviewColor.saffron)
                    }
                    if let referenceOrigin {
                        Text(referenceOrigin).font(.subheadline.bold())
                    }
                    content
                }
                .padding(.horizontal, 15).padding(.vertical, 12)
                .background(ReviewColor.button, in: UnevenRoundedRectangle(
                    topLeadingRadius: 15, bottomLeadingRadius: 15, bottomTrailingRadius: 4, topTrailingRadius: 15))

                HStack(spacing: 4) {
                    timestamp
                        .font(.subheadline.monospacedDigit()).foregroundStyle(ReviewColor.muted)
                        .accessibilityHidden(true)
                    if !archived {
                        TranscriptCopyButton(title: String(localized: "Copy Message"), text: message.body)
                            .labelStyle(.iconOnly)
                            .focused($copyFocused)
                    }
                }
                .padding(.trailing, 4)
                .opacity(hovering || copyFocused ? 1 : 0)
                .animation(reduceMotion || copyFocused ? nil : CueMotion.dismiss, value: hovering)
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
            let steps = activity?.recordedSteps ?? []
            VStack(alignment: .leading, spacing: 7) {
                if !continuesReply || !steps.isEmpty {
                    replyHeader(steps: steps.count)
                }
                if showsHistory && !steps.isEmpty {
                    ActivitySteps(rows: steps.map { .init(agent: message.author, step: $0) })
                        .padding(.vertical, 4).transition(.opacity)
                }
                content
            }
            .frame(maxWidth: 680, alignment: .leading)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func replyHeader(steps: Int) -> some View {
        HStack(spacing: 9) {
            if let author = Agent(rawValue: message.author) {
                HStack(spacing: 7) {
                    AgentMark(agent: author)
                    Text(author.rawValue).font(.body.weight(.semibold)).foregroundStyle(ReviewColor.text)
                    if let peer = message.peerRecipient {
                        Text(String(localized: "to \(peer.rawValue)")).font(.subheadline).foregroundStyle(ReviewColor.muted)
                    }
                }.accessibilityElement(children: .combine)
            } else {
                Text(referenceOrigin ?? message.displayAuthor).font(.subheadline.bold())
            }
            timestamp
                .font(.subheadline.monospacedDigit()).foregroundStyle(ReviewColor.muted)
                .cueTooltip(message.date.formatted(date: .complete, time: .shortened))
                .accessibilityLabel(message.date.formatted(date: .complete, time: .shortened))
            if steps > 0 {
                Spacer(minLength: 0)
                Button {
                    withAnimation(reduceMotion ? nil : CueMotion.reveal) { showsHistory.toggle() }
                } label: {
                    HStack(spacing: 4) {
                        Text(InlineActivitySummary.stepCount(steps)).font(.callout)
                        TablerIcon("chevron-down", size: 13).rotationEffect(.degrees(showsHistory ? 180 : 0))
                    }
                    .padding(.horizontal, 4).frame(minHeight: 26).foregroundStyle(ReviewColor.muted)
                }
                .buttonStyle(WorkspaceRowStyle())
                .accessibilityValue(showsHistory ? String(localized: "Expanded") : String(localized: "Collapsed"))
                .cueTooltip(showsHistory ? String(localized: "Hide Steps") : String(localized: "Show All Steps"))
            }
        }
    }

    @ViewBuilder private var content: some View {
        if archived {
            Text(verbatim: message.body).font(Font(CueTypography.message)).lineSpacing(5).textSelection(.enabled)
        } else {
            MessageBody(text: message.body, accessibilityName: String(localized: "Message from \(message.displayAuthor)"),
                        directory: directory)
                .environment(\.messageSkills, message.skillNames)
                .environment(\.messageRecipients, message.fromUser ? message.mode?.recipients ?? [] : [])
            ForEach(message.references) { ref in
                Button { openReference(ref.id) } label: {
                    Label(ref.title, tabler: "external-link", size: 14).lineLimit(2)
                }.buttonStyle(.link).cueTooltip(String(localized: "Open referenced conversation"))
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
        if message.readerConfirmed, let reader = message.peerRecipient ?? message.mode?.receiptReader, message.parent != nil {
            AgentIdentityLabel(reader, title: String(localized: "Read by \(reader.rawValue)"))
                .font(.caption).foregroundStyle(ReviewColor.muted)
        }
    }
}
