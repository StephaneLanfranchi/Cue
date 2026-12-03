import Darwin
import SwiftUI

private struct AgentQuestion: Decodable {
    struct Choice: Decodable { let label, detail: String }
    let title, context: String
    let choices: [Choice]
}

struct InlineActivity: Identifiable {
    struct Step: Identifiable {
        let id, title, status: String
        let date: Double?
    }

    fileprivate struct Question: Identifiable {
        let id: String
        let data: AgentQuestion
        let answer: String?
    }

    struct ID: Hashable { let parent: Int; let agent: String }
    let id: ID
    let requestID: Int
    var agent: String { id.agent }
    let started: Double
    var latestStart: Double
    var status: String
    private(set) var steps: [Step] = []
    fileprivate var questions: [Question] = []
    var pendingQuestionID: String? { questions.last(where: { $0.answer == nil })?.id }
    func containsQuestion(_ id: String) -> Bool { questions.contains { $0.id == id } }
    var hasQuestions: Bool { !questions.isEmpty }
    var isActive: Bool { ["running", "blocked"].contains(status) }

    init(id: ID, requestID: Int, started: Double, status: String) {
        self.id = id
        self.requestID = requestID
        self.started = started
        self.latestStart = started
        self.status = status
    }

    static func load(project: Project, requests: [Int]) async throws -> [Int: [Self]] {
        try await Task.detached(priority: .utility) {
            let file = LocalMail.relay.appending(path: "runtime.sqlite3")
            guard !requests.isEmpty, FileManager.default.fileExists(atPath: file.path) else { return [:] }
            let db = try ActivityDatabase(file: file)
            var installed = false
            try db.read("SELECT 1 FROM sqlite_master WHERE type='table' AND name='chat_turns'") { _ in installed = true }
            guard installed else { return [:] }
            let decoder = JSONDecoder()
            var groups: [ID: Self] = [:]
            let ids = requests.map(String.init).joined(separator: ",")
            var hasJournal = false
            try db.read("SELECT 1 FROM sqlite_master WHERE type='table' AND name='turn_steps'") { _ in hasJournal = true }
            var journal: [String: [Step]] = [:]
            if hasJournal {
                try db.read("""
                    SELECT t.id,e.id,e.observed,e.title,e.status FROM turn_steps e JOIN turns t ON t.id=e.turn_id
                    WHERE t.project=? AND t.request_id IN (\(ids)) AND t.receipt=0 ORDER BY e.id
                    """, [project.directory]) { row in
                        guard let turn = row.string(0), let event = row.number(1), let title = row.string(3),
                              title != "StructuredOutput", let status = row.string(4) else { return }
                        journal[turn, default: []].append(Step(id: "event-\(event)", title: title, status: status, date: row.timestamp(2)))
                    }
            }
            try db.read("""
                SELECT coalesce(c.parent,t.request_id),t.id,t.request_id,t.agent,t.started,t.status,t.tasks,
                       q.payload,q.response,q.created,t.owner_pid,t.updated,q.answered,t.detail
                FROM turns t LEFT JOIN chat_turns c ON t.id=c.turn_id LEFT JOIN chat_questions q ON q.turn_id=t.id
                WHERE t.project=? AND t.request_id IN (\(ids)) AND t.receipt=0 ORDER BY t.started
                """, [project.directory]) { row in
                    guard let parent = row.number(0), let turn = row.string(1), let request = row.number(2),
                          let agent = row.string(3), let start = row.timestamp(4), var status = row.string(5) else { return }
                    if status == "running", let owner = row.number(10).flatMap(Int32.init(exactly:)),
                       owner > 0, kill(owner,0) == -1, errno == ESRCH { status = "interrupted" }
                    let id = ID(parent: parent, agent: agent)
                    var activity = groups[id] ?? Self(id: id, requestID: request, started: start, status: status)
                    activity.steps.append(Step(id: turn + "-start", title: String(localized: "Work started"), status: "running", date: start))
                    if let events = journal[turn] {
                        activity.steps += events
                    } else {
                        let tasks = try decoder.decode([ActivityTask].self, from: Data((row.string(6) ?? "[]").utf8))
                        for task in tasks where task.title != "StructuredOutput" {
                            activity.steps.append(Step(id: turn + task.id, title: task.title, status: task.status, date: task.started))
                        }
                    }
                    if ["failed", "interrupted", "cancelled"].contains(status) {
                        activity.steps.append(Step(id: turn + "-end", title: row.string(13) ?? activityStatus(status),
                                                   status: status, date: row.timestamp(11)))
                    }
                    if let raw = row.string(7) {
                        let question = try decoder.decode(AgentQuestion.self, from: Data(raw.utf8))
                        let answer = row.string(8)
                        activity.questions.append(Question(id: turn, data: question, answer: answer))
                        activity.steps.append(Step(id: turn, title: String(localized: "Question for you"), status: "blocked", date: row.timestamp(9)))
                        if answer != nil {
                            activity.steps.append(Step(id: turn + "-answer", title: String(localized: "Instructions received"), status: "answered", date: row.timestamp(12)))
                            status = "answered"
                        }
                    }
                    activity.latestStart = start
                    activity.status = status
                    groups[id] = activity
                }
            return Dictionary(grouping: groups.values
                .sorted { $0.started < $1.started }, by: \.requestID)
        }.value
    }
}

struct PublicationRetry {
    let agent: Agent
    let isReply: Bool
    let failedAt: Double?
    let retryAt: Date
    let detail: String

    var title: String {
        isReply ? String(localized: "Failed to publish the reply from \(agent.rawValue)") : String(localized: "Failed to send the request to \(agent.rawValue)")
    }

    var caption: String {
        let today = Calendar.current.isDateInToday(retryAt)
        let time = retryAt.formatted(date: today ? .omitted : .abbreviated, time: .shortened)
        return today ? String(localized: "\(title) · Retrying at \(time)")
            : String(localized: "\(title) · Retrying on \(time)")
    }

    init?(job: [String: Any], request: Message, replies: [Message]) {
        guard job["target"] as? Int == request.id, request.mode != nil,
              let retry = job["retry_after"] as? Double, job["error_phase"] as? String == "publication",
              let operation = job["error_operation"] as? String, ["send", "reply"].contains(operation),
              let name = job["error_agent"] as? String, let agent = Agent(rawValue: name),
              let parent = job["error_parent"] as? Int else { return nil }
        self.agent = agent
        isReply = operation == "reply"
        detail = job["error"] as? String ?? String(localized: "The mailbox did not confirm publication.")
        let author = agent.rawValue
        guard !isReply || !replies.contains(where: { $0.parent == parent && $0.author == author }) else { return nil }
        failedAt = job["error_at"] as? Double
        retryAt = Date(timeIntervalSince1970: retry)
    }

    static func load(project: Project, requests: [Message], replies: [Int: [Message]]) async throws -> [Int: Self] {
        try await Task.detached(priority: .utility) {
            var result: [Int: Self] = [:]
            for request in requests {
                let answers = replies[request.id] ?? []
                guard let mode = request.mode, answers.count < mode.replies else { continue }
                let file = LocalMail.relay.appending(path: "project-\(project.id).chat.waiting-\(request.id).json")
                do {
                    if let job = try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any] {
                        result[request.id] = Self(job: job, request: request, replies: answers)
                    }
                } catch let error as CocoaError where error.code == .fileReadNoSuchFile { continue }
            }
            return result
        }.value
    }
}

struct InlineActivitySummary: View {
    let activities: [InlineActivity]
    let mode: ChatMode
    private var recipients: [Agent] { mode.recipients }
    let prerequisites: [String: [String]]
    let replies: [Message]
    var publicationRetry: PublicationRetry?
    @State private var expanded = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private struct Entry: Identifiable {
        let agent: String
        let step: InlineActivity.Step
        var id: String { step.id }
    }

    private var entries: [Entry] {
        let steps = activities.flatMap { activity in activity.steps.map { Entry(agent: activity.agent, step: $0) } }
        let publications = replies.filter { Agent(rawValue: $0.author) != nil }.map { reply in
            Entry(agent: reply.author, step: .init(id: "mail-\(reply.id)", title: String(localized: "Reply published"), status: "completed",
                                                  date: reply.date.timeIntervalSince1970))
        }
        var rows = (steps + publications).sorted { ($0.step.date ?? 0) < ($1.step.date ?? 0) }
        if let retry = publicationRetry {
            rows.append(Entry(agent: retry.agent.rawValue, step: .init(id: "publication-retry", title: retry.detail,
                                                                       status: "failed", date: retry.failedAt)))
        }
        return rows
    }

    var agentProgress: [RequestAgentProgress] {
        let sources = recipients.filter { prerequisites[$0.rawValue] == nil }
        let ordered = sources + recipients.filter { prerequisites[$0.rawValue] != nil }
        return ordered.map { agent in
            let turn = activities.filter { $0.agent == agent.rawValue }.max { $0.latestStart < $1.latestStart }
            let reply = replies.last { $0.author == agent.rawValue }
            let required = prerequisites[agent.rawValue] ?? []
            let inputs = replies.filter { required.contains($0.author) }
            let latestInput = inputs.max { $0.date < $1.date }
            let observedStart = turn?.latestStart ?? 0
            let prerequisitesMet = !required.isEmpty && Set(inputs.map(\.author)) == Set(required)
            let source = prerequisitesMet && (latestInput?.date.timeIntervalSince1970 ?? .infinity) <= observedStart
                ? latestInput.flatMap { Agent(rawValue: $0.author) } : nil
            let published = reply.map { $0.date.timeIntervalSince1970 >= observedStart } ?? false
            let state: RequestAgentState
            if publicationRetry?.agent == agent { state = .publicationFailed }
            else if turn?.pendingQuestionID != nil { state = .question }
            else if let turn, ["failed", "cancelled", "interrupted"].contains(turn.status) { state = .interrupted }
            else if published { state = .published }
            else if turn?.status == "running" { state = .running }
            else { state = .waiting }
            return RequestAgentProgress(agent: agent, state: state, started: turn?.latestStart, lastPrerequisite: source)
        }
    }

    private func caption(_ progress: [RequestAgentProgress]) -> String {
        if let retry = publicationRetry { return retry.caption }
        if let asks = progress.first(where: { $0.state == .question }) { return String(localized: "\(asks.agent.mention) is waiting for your reply") }
        let published = Set(progress.filter { $0.state == .published }.map { $0.agent.rawValue })
        let running = progress.filter { $0.state == .running }
        var detail: String
        if let active = running.first {
            if running.count > 1 {
                detail = String(localized: "\(running.map { $0.agent.mention }.formatted(.list(type: .and))) are working")
            } else if prerequisites[active.agent.rawValue] != nil { detail = String(localized: "\(active.agent.mention) is preparing the summary") }
            else if let task = activities.last(where: { $0.agent == active.agent.rawValue })?.steps.last,
                    task.status == "running", !task.id.hasSuffix("-start") { detail = "\(active.agent.mention) · \(task.title)" }
            else { detail = String(localized: "\(active.agent.mention) is working") }
        } else if let stopped = progress.first(where: { $0.state == .interrupted }) {
            detail = String(localized: "Work by \(stopped.agent.mention) was interrupted")
        } else if replies.count >= mode.replies && published.count == recipients.count {
            detail = prerequisites.isEmpty ? (replies.count == 1 ? String(localized: "Reply published") : String(localized: "Replies published")) : String(localized: "Summary published")
        } else if let waiting = progress.first(where: { item in
            prerequisites[item.agent.rawValue]?.contains(where: { !published.contains($0) }) == true
        }) {
            let missing = (prerequisites[waiting.agent.rawValue] ?? []).filter { !published.contains($0) }
            detail = String(localized: "\(waiting.agent.mention) is waiting for \(missing.formatted(.list(type: .and)))")
        } else { detail = String(localized: "Waiting for a reply") }
        let expected = Set(prerequisites.values.joined())
        if !expected.isEmpty {
            let received = published.intersection(expected).count
            detail += expected.count == 1
                ? String(localized: " · \(received)/1 reply")
                : String(localized: " · \(received)/\(expected.count) replies")
        }
        return detail
    }

    var body: some View {
        let rows = entries
        let progress = agentProgress
        let status = caption(progress)
        let stepCount = rows.count == 1 ? String(localized: "1 step") : String(localized: "\(rows.count) steps")
        VStack(alignment: .leading, spacing: 0) {
            Divider()
            Button {
                withAnimation(reduceMotion ? nil : .easeOut(duration: 0.16)) { expanded.toggle() }
            } label: {
                HStack(spacing: 8) {
                    VStack(alignment: .leading, spacing: 6) {
                        AgentStatusStrip(agents: progress)
                        Text(status).font(.caption).foregroundStyle(ReviewColor.muted)
                            .contentTransition(.opacity)
                            .animation(reduceMotion ? nil : .easeOut(duration: 0.20), value: status)
                    }.padding(.vertical, 9)
                    Spacer(minLength: 4)
                    Text(stepCount).font(.caption.monospacedDigit()).foregroundStyle(ReviewColor.muted)
                    TablerIcon("chevron-down", size: 13).rotationEffect(.degrees(expanded ? 180 : 0))
                        .foregroundStyle(ReviewColor.muted)
                }.frame(minHeight: 44).contentShape(Rectangle())
            }.buttonStyle(.plain)
                .accessibilityLabel(String(localized: "Summary, \(status), \(stepCount)"))
                .accessibilityValue(([expanded ? String(localized: "Expanded") : String(localized: "Collapsed")] + progress.map { "\($0.agent.rawValue), \($0.state.label)" }).joined(separator: ". "))
                .help(expanded ? String(localized: "Hide Steps") : String(localized: "Show All Steps"))
            if expanded {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(rows) { row in
                        HStack(alignment: .firstTextBaseline, spacing: 9) {
                            if let date = row.step.date {
                                Text(Date(timeIntervalSince1970: date), format: .dateTime.hour().minute().second())
                                    .font(.caption.monospacedDigit()).foregroundStyle(ReviewColor.muted)
                            }
                            AgentIdentityLabel(source: row.agent, size: 13)
                                .frame(width: 92, alignment: .leading).foregroundStyle(ReviewColor.muted)
                            Text(row.step.title)
                            Spacer(minLength: 0)
                            TablerIcon(activityIcon(row.step.status), size: 12).foregroundStyle(ReviewColor.muted)
                                .accessibilityLabel(activityStatus(row.step.status))
                        }.accessibilityElement(children: .combine)
                            .transition(.opacity.combined(with: .offset(y: 2)))
                    }
                    if rows.isEmpty { Text(String(localized: "Waiting for the first step.")).foregroundStyle(ReviewColor.muted) }
                }.font(.subheadline).padding(.bottom, 12).textSelection(.enabled)
                    .animation(reduceMotion ? nil : .easeOut(duration: 0.18), value: rows.count)
            }
            Divider()
        }
    }
}

struct InlineActivityQuestions: View {
    let activity: InlineActivity
    var readOnly = false
    var visibilityChanged: (String, Bool) -> Void = { _, _ in }
    let send: (String, String, String) async throws -> Void
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            AgentIdentityLabel(source: activity.agent, size: 15).font(.subheadline.bold())
            ForEach(activity.questions) { question in
                Group {
                    if let answer = question.answer {
                        VStack(alignment: .leading, spacing: 6) {
                            Text(question.data.title).font(.headline)
                            Text(String(localized: "Your reply to \(activity.agent)")).font(.caption).foregroundStyle(ReviewColor.muted)
                            Text(answer).textSelection(.enabled)
                        }.padding(16)
                    } else if readOnly {
                        VStack(alignment: .leading, spacing: 6) {
                            Text(question.data.title).font(.headline)
                            Text(question.data.context)
                            Text(String(localized: "Waiting for a reply")).font(.caption).foregroundStyle(ReviewColor.muted)
                        }.padding(16)
                    } else {
                        InlineQuestionForm(question: question.data, agent: activity.agent) { option, text in
                            try await send(question.id, option, text)
                        }
                    }
                }.id(question.id)
                .onScrollVisibilityChange(threshold: 0.01) { visibilityChanged(question.id, $0) }
                .onDisappear { visibilityChanged(question.id, false) }
            }
        }
        .foregroundStyle(ReviewColor.text).frame(maxWidth: .infinity, alignment: .leading)

    }
}

private struct InlineQuestionForm: View {
    let question: AgentQuestion
    let agent: String
    let send: (String, String) async throws -> Void
    @State private var choice: Int?
    @State private var draft = ""
    @State private var submitting = false
    @State private var error: String?
    @FocusState private var editing: Bool

    private var custom: Bool { choice == question.choices.count }
    private let answerLimit = 4_000
    // The relay validates the trimmed answer in Unicode code points.
    private var answerLength: Int { draft.trimmingCharacters(in: .whitespacesAndNewlines).unicodeScalars.count }
    private var valid: Bool {
        choice != nil && (!custom || (1...answerLimit).contains(answerLength))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(question.title).font(.system(size: 17, weight: .semibold)).tracking(-0.5).accessibilityAddTraits(.isHeader)
            Text(question.context).font(.system(size: 13)).foregroundStyle(ReviewColor.muted).padding(.bottom, 9)
            ForEach(0...question.choices.count, id: \.self) { i in
                let other = i == question.choices.count
                let label = other ? String(localized: "Other reply") : question.choices[i].label
                let detail = other ? String(localized: "Describe the behavior you want.") : question.choices[i].detail
                Button {
                    choice = i
                    if other { editing = true }
                } label: {
                    HStack(alignment: .top, spacing: 11) {
                        ZStack {
                            Circle().strokeBorder(choice == i ? ReviewColor.saffron : ReviewColor.muted)
                            if choice == i { Circle().fill(ReviewColor.saffron).padding(4) }
                        }.frame(width: 15, height: 15).padding(.top, 2)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(label).font(.system(size: 14, weight: .medium))
                            Text(detail).font(.system(size: 12)).foregroundStyle(ReviewColor.muted)
                        }
                        Spacer(minLength: 0)
                    }
                    .padding(10).background(choice == i ? ReviewColor.selected : .clear, in: RoundedRectangle(cornerRadius: 7))
                    .overlay { if choice == i { RoundedRectangle(cornerRadius: 7).strokeBorder(ReviewColor.codeEdge) } }
                    .contentShape(Rectangle())
                }.buttonStyle(WorkspaceRowStyle())
                    .accessibilityLabel(label).accessibilityHint(detail)
                    .accessibilityAddTraits(choice == i ? .isSelected : [])
            }
            if custom {
                TextField(String(localized: "Your reply…"), text: $draft, axis: .vertical)
                    .lineLimit(2...5).textFieldStyle(.roundedBorder).focused($editing)
                    .onSubmit(sendReply)
                let excess = answerLength - answerLimit
                if excess > 0 {
                    Label(excess == 1
                          ? String(localized: "Remove 1 character to send your reply (limit: \(answerLimit)).")
                          : String(localized: "Remove \(excess) characters to send your reply (limit: \(answerLimit))."),
                          tabler: "alert-circle", size: 13)
                        .font(.caption).foregroundStyle(.red)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            if let error { Text(error).font(.callout).foregroundStyle(.red) }
            submit.padding(.top, 6)
        }
        .disabled(submitting).padding(.leading, 22).padding(.vertical, 4)
    }

    private func sendReply() {
        guard let choice, valid, !submitting else { return }
        submitting = true
        error = nil
        Task {
            do { try await send(custom ? "other" : String(choice), draft) }
            catch { self.error = error.localizedDescription; submitting = false }
        }
    }

    private var submit: some View {
        Button(action: sendReply) {
            Text(submitting ? String(localized: "Sending…") : String(localized: "Reply to \(agent)"))
                .font(.system(size: 13, weight: .medium)).padding(.horizontal, 12).padding(.vertical, 6)
                .overlay { RoundedRectangle(cornerRadius: 6).strokeBorder(valid ? ReviewColor.saffron : ReviewColor.muted) }
                .opacity(valid && !submitting ? 1 : 0.55)
        }.buttonStyle(.plain).disabled(!valid || submitting)
    }
}
