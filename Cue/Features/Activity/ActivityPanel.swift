import Darwin
import SQLite3
import SwiftUI

struct ActivityTask: Decodable, Identifiable {
    let id, title, kind, status: String
    var started: Double?
}

private struct ActivityEntry: Identifiable {
    let id, agent, status: String
    let requestID: Int?
    let time: Date
    var started: Date?
    var title: String
    var detail: String?
    var tasks: [ActivityTask] = []
    var phases: [ActivityEntry] = []
    var summary: String?
    var chatParent: Int?
    var question: String?
    var questionPassage: NotificationPassage? {
        guard question != nil, let requestID else { return nil }
        let turn = phases.first { $0.question != nil }?.id ?? id
        return NotificationPassage(message: requestID, turn: turn)
    }
    var discussion: String?
    var isCurrent: Bool { ["running", "pending", "retry", "blocked", "waitingReferences"].contains(status) }
}

struct TokenCount {
    var input = 0, output = 0, measured = 0, attempts = 0
    var total: Int { input + output }

    static func + (lhs: Self, rhs: Self) -> Self {
        Self(input: lhs.input + rhs.input, output: lhs.output + rhs.output,
             measured: lhs.measured + rhs.measured, attempts: lhs.attempts + rhs.attempts)
    }
}

struct UsageDay: Identifiable {
    let date: Date
    var counts: [Agent: TokenCount] = [:]
    var id: Date { date }
    var hasMeasurements: Bool { Agent.collaborators.contains { (counts[$0]?.measured ?? 0) > 0 } }

    static func history(ending now: Date, calendar: Calendar = .current) -> [Self] {
        let today = calendar.startOfDay(for: now)
        return (-29...0).compactMap { offset in
            calendar.date(byAdding: .day, value: offset, to: today).map { Self(date: $0) }
        }
    }
}

private struct ProviderSessions: Decodable {
    struct Session: Decodable, Identifiable {
        let id, agent, title, status, kind: String
        let time: Double
        var tasks: [ActivityTask]?
        var isBackground: Bool { ["background", "subagent", "Arrière-plan", "Sous-agent"].contains(kind) }
    }
    var sessions: [Session] = []
    var issues: [String] = []
}

private struct ActivitySnapshot {
    var entries: [ActivityEntry] = []
    var days: [UsageDay] = []
    var claudeLimits: [QuotaWindow] = []
    var issues: [String] = []
}

struct ActivityRow {
    let statement: OpaquePointer
    func string(_ column: Int32) -> String? {
        sqlite3_column_text(statement, column).map { String(cString: $0) }
    }
    func number(_ column: Int32) -> Int? {
        sqlite3_column_type(statement, column) == SQLITE_NULL ? nil : Int(sqlite3_column_int64(statement, column))
    }
    func timestamp(_ column: Int32) -> Double? {
        sqlite3_column_type(statement, column) == SQLITE_NULL ? nil : sqlite3_column_double(statement, column)
    }
}

final class ActivityDatabase {
    private let db: OpaquePointer

    init(file: URL) throws {
        db = try LocalMail.openForReading(file)
        sqlite3_busy_timeout(db, 750)
    }
    deinit { sqlite3_close(db) }

    func read(_ sql: String, _ bindings: [String] = [], row: (ActivityRow) throws -> Void) throws {
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
            throw MailError(String(localized: "Local data unavailable."))
        }
        for (offset, value) in bindings.enumerated() {
            sqlite3_bind_text(statement, Int32(offset + 1), value, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
        }
        var status = sqlite3_step(statement)
        while status == SQLITE_ROW {
            try row(ActivityRow(statement: statement))
            status = sqlite3_step(statement)
        }
        guard status == SQLITE_DONE else { throw MailError(String(localized: "Couldn’t finish reading local data.")) }
    }
}

private actor ActivityStore {
    private let relayDirectory: URL
    private let mailboxFile: URL
    private var storedRequests = StoredRequests()

    init(relayDirectory: URL = LocalMail.relay,
         mailboxFile: URL = LocalMail.mailbox) {
        self.relayDirectory = relayDirectory
        self.mailboxFile = mailboxFile
    }

    private struct Lane: Decodable {
        let cursor: Int
        let error: String?
        let error_agent: String?
        let retry_after: Double?
        let target: Int?
        let waiting: String?
    }

    private struct ClaudeLimit: Decodable {
        let rateLimitType, status: String?
        let utilization, resetsAt: Double?
    }

    func snapshot(project: Project?, consumption: Bool, requestIDs: Set<Int>? = nil, thread: String? = nil) -> ActivitySnapshot {
        let runtime = relayDirectory.appending(path: "runtime.sqlite3")
        var result = ActivitySnapshot()
        if consumption { result.days = UsageDay.history(ending: .now) }
        if FileManager.default.fileExists(atPath: runtime.path) {
            do {
                let db = try ActivityDatabase(file: runtime)
                if consumption {
                    try readClaudeLimits(db, into: &result)
                    if let project { try readDailyUsage(db, project: project, into: &result) }
                } else if let project {
                    try readTurns(db, project: project, requestIDs: requestIDs, into: &result)
                    if let thread {
                        try readPlanUpdates(db, project: project, thread: thread, into: &result)
                    }
                }
            } catch {
                result.issues.append(String(localized: "Couldn’t access the agent log."))
            }
        } else if !consumption, project != nil {
            result.issues.append(String(localized: "Agent log unavailable."))
        }
        if !consumption, let project {
            do { try readQueue(project: project, into: &result) }
            catch { result.issues.append(String(localized: "Couldn’t access the Cue queue.")) }
        }
        if let requestIDs {
            // Entries without message IDs were fetched directly for this discussion.
            result.entries.removeAll { $0.requestID.map(requestIDs.contains) == false }
        }
        return result
    }

    private func readClaudeLimits(_ db: ActivityDatabase, into result: inout ActivitySnapshot) throws {
        // The most recent event for each window may come from another project.
        try db.read("""
            WITH events AS (
                SELECT e.value AS value, coalesce(json_extract(e.value,'$.observed_at'),t.updated) AS observed,
                    row_number() OVER (PARTITION BY json_extract(e.value,'$.rateLimitType')
                                       ORDER BY coalesce(json_extract(e.value,'$.observed_at'),t.updated) DESC, t.rowid DESC) AS rank
                FROM turns t, json_each(t.rate_limits) e WHERE t.agent='Claude Code'
            ) SELECT value, observed FROM events WHERE rank=1 ORDER BY json_extract(value,'$.rateLimitType')
            """) { row in
            guard let raw = row.string(0),
                  let event = try? JSONDecoder().decode(ClaudeLimit.self, from: Data(raw.utf8)) else { return }
            let name = event.rateLimitType ?? "account"
            let titles = ["five_hour": String(localized: "5 hours"), "seven_day": String(localized: "7 days"), "seven_day_opus": String(localized: "Opus · 7 days"),
                          "seven_day_sonnet": String(localized: "Sonnet · 7 days"), "overage": String(localized: "Extra usage"), "account": String(localized: "Account")]
            let percent = event.utilization.flatMap { (0...1).contains($0) ? $0 * 100 : nil }
            result.claudeLimits.append(QuotaWindow(id: name, bucket: titles[name] ?? name, slot: "",
                minutes: nil, percent: percent, reset: event.resetsAt, status: event.status, recorded: row.timestamp(1)))
        }
    }

    private func readDailyUsage(_ db: ActivityDatabase, project: Project, into result: inout ActivitySnapshot) throws {
        guard let first = result.days.first, let last = result.days.last,
              let end = Calendar.current.date(byAdding: .day, value: 1, to: last.date) else { return }
        let index = Dictionary(uniqueKeysWithValues: result.days.indices.map { (result.days[$0].date, $0) })
        // Group by local calendar date. Days around a clock change can last 23 or 25 hours.
        try db.read("""
            SELECT unixepoch(date(started, 'unixepoch', 'localtime'), 'utc') AS day, agent,
                sum(CASE WHEN output_tokens IS NOT NULL THEN input_tokens END),
                sum(CASE WHEN input_tokens IS NOT NULL THEN output_tokens END),
                count(input_tokens+output_tokens), count(*)
            FROM turns WHERE project=? AND started>=? AND started<? GROUP BY day, agent
            """, [project.directory, String(first.date.timeIntervalSince1970), String(end.timeIntervalSince1970)]) { row in
            guard let timestamp = row.timestamp(0), let agent = row.string(1).flatMap(Agent.init(rawValue:)),
                  let offset = index[Date(timeIntervalSince1970: timestamp)] else { return }
            result.days[offset].counts[agent] = TokenCount(input: row.number(2) ?? 0, output: row.number(3) ?? 0,
                                                          measured: row.number(4) ?? 0, attempts: row.number(5) ?? 0)
        }
    }

    private func readTurns(_ db: ActivityDatabase, project: Project, requestIDs: Set<Int>?, into result: inout ActivitySnapshot) throws {
        let scope: String
        if let requestIDs {
            guard !requestIDs.isEmpty else { return }
            // IDs come from local integer message keys. Include older turns of the selected conversation.
            scope = "request_id IN (" + requestIDs.map(String.init).joined(separator: ",") + ")"
        } else {
            scope = """
                (status IN ('running','blocked') OR updated>=unixepoch('now','localtime','start of day','utc') OR id IN
                    (SELECT id FROM turns WHERE project=?1 AND receipt=0 ORDER BY updated DESC LIMIT 30))
                """
        }
        var hasQuestions = false
        try db.read("SELECT count(*) FROM sqlite_master WHERE type='table' AND name IN ('chat_turns','chat_questions')") {
            hasQuestions = $0.number(0) == 2
        }
        let questionFields = hasQuestions
            ? "(SELECT parent FROM chat_turns WHERE turn_id=turns.id), (SELECT json_extract(payload,'$.title') FROM chat_questions WHERE turn_id=turns.id AND response IS NULL)"
            : "NULL,NULL"
        try db.read("""
            WITH recent AS (SELECT id, request_id FROM turns WHERE project=?1 AND receipt=0 AND \(scope))
            SELECT id, agent, status, request_id, updated, started, detail, tasks, model, owner_pid, \(questionFields) FROM turns
            WHERE project=?1 AND receipt=0 AND (id IN (SELECT id FROM recent)
                OR request_id IN (SELECT request_id FROM recent))
            ORDER BY (status='running') DESC, updated DESC
            """, [project.directory]) { row in
            guard let id = row.string(0), let agent = row.string(1), let recordedStatus = row.string(2),
                  let timestamp = row.timestamp(4) else { return }
            let status = observedStatus(recordedStatus, owner: row.number(9))
            let tasks = row.string(7).flatMap { try? JSONDecoder().decode([ActivityTask].self, from: Data($0.utf8)) } ?? []
            let detail = [row.string(8), row.string(6)]
                .compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
            result.entries.append(ActivityEntry(id: id, agent: agent, status: status, requestID: row.number(3),
                time: Date(timeIntervalSince1970: timestamp), started: row.timestamp(5).map(Date.init(timeIntervalSince1970:)),
                title: String(localized: "\(agent) run"),
                detail: detail.isEmpty ? nil : detail, tasks: tasks, chatParent: row.number(10), question: row.string(11)))
        }
        // A question and its resumed CLI turns belong to the same intervention.
        let continuations = Dictionary(grouping: result.entries.filter { $0.chatParent != nil }, by: \.chatParent)
        var merged = Set<String>()
        result.entries = result.entries.compactMap { entry in
            guard let parent = entry.chatParent else { return entry }
            let turns = (continuations[parent] ?? []).filter { $0.requestID == entry.requestID && $0.agent == entry.agent }
            guard turns.count > 1 else { return entry }
            guard merged.insert(entry.id).inserted else { return nil }
            merged.formUnion(turns.map(\.id))
            let ordered = turns.sorted { ($0.started ?? $0.time) < ($1.started ?? $1.time) }
            var latest = ordered[ordered.count - 1]
            latest.started = ordered.first?.started
            latest.tasks = ordered.flatMap { turn in turn.tasks.map { task in
                ActivityTask(id: turn.id + task.id, title: task.title, kind: task.kind, status: task.status, started: task.started)
            } }
            return latest
        }

    }

    private func observedStatus(_ status: String, owner: Int?) -> String {
        guard status == "running", let pid = owner.flatMap(Int32.init(exactly:)), pid > 0,
              kill(pid, 0) == -1, errno == ESRCH else { return status }
        return "interrupted"
    }

    // These actions run outside the message queue and have no request ID in the turn journal.
    private func readPlanUpdates(_ db: ActivityDatabase, project: Project, thread: String, into result: inout ActivitySnapshot) throws {
        var hasPlans = false
        try db.read("SELECT 1 FROM sqlite_master WHERE type='table' AND name='cue_plan_updates'") { _ in hasPlans = true }
        guard hasPlans else { return }
        try db.read("""
            SELECT 'plan-' || id,agent,CASE WHEN error IS NOT NULL THEN 'failed'
                   WHEN revision IS NULL THEN 'running' ELSE 'completed' END,updated,owner,error
            FROM cue_plan_updates WHERE project=? AND thread=? AND id NOT LIKE 'parallel-%' AND id NOT LIKE 'assign-%'
            """, [project.directory, thread]) { row in
            guard let id = row.string(0), let agent = row.string(1), let status = row.string(2),
                  let timestamp = row.timestamp(3) else { return }
            result.entries.append(ActivityEntry(id: id, agent: agent, status: observedStatus(status, owner: row.number(4)),
                requestID: nil, time: Date(timeIntervalSince1970: timestamp), title: String(localized: "Plan update"), detail: row.string(5)))
        }
        result.entries.sort { $0.time > $1.time }
    }

    private func readQueue(project: Project, into result: inout ActivitySnapshot) throws {
        let db = try ActivityDatabase(file: mailboxFile)
        let ids = Set(result.entries.compactMap(\.requestID))
        var consultations: [Int: ChatMode] = [:]
        if !ids.isEmpty {
            var subjects = [Int: (title: String, discussion: String?)]()
            let numbers = ids.map(String.init).joined(separator: ",")
            try db.read("SELECT id,subject,topic,thread_id FROM messages WHERE project_id=? AND id IN (\(numbers))",
                        [String(project.id)]) { row in
                guard let id = row.number(0) else { return }
                if let title = row.string(1) {
                    subjects[id] = requestTitle(title, topic: row.string(2), project: project, thread: row.string(3))
                }
                if let mode = Self.chatMode(row.string(2)), mode.isConsultation { consultations[id] = mode }
            }
            for index in result.entries.indices {
                if let id = result.entries[index].requestID, let subject = subjects[id] {
                    result.entries[index].title = subject.title
                    result.entries[index].discussion = subject.discussion
                }
            }
        }
        let url = relayDirectory.appending(path: "project-\(project.id).chat.json")
        let recipients = Agent.allCases.map { _ in "(?,?)" }.joined(separator: ",")
        let identities = Agent.allCases.flatMap { [$0.program, $0.address] }
        let inProgress = Set(result.entries.filter { ["running", "blocked"].contains($0.status) }.compactMap(\.requestID))
        var queue = [ActivityEntry]()
        if FileManager.default.fileExists(atPath: url.path) {
            let lane = try JSONDecoder().decode(Lane.self, from: Data(contentsOf: url))
            var reserved = [Int: Lane]()
            let prefix = url.deletingPathExtension().lastPathComponent + ".waiting-"
            for file in try FileManager.default.contentsOfDirectory(at: relayDirectory, includingPropertiesForKeys: nil)
                where file.lastPathComponent.hasPrefix(prefix) && file.pathExtension == "json" {
                do {
                    let job = try JSONDecoder().decode(Lane.self, from: Data(contentsOf: file))
                    if let target = job.target { reserved[target] = job }
                } catch let error as CocoaError where error.code == .fileReadNoSuchFile { continue }
            }
            let reservedIDs = reserved.keys.map(String.init).joined(separator: ",")
            let requests = reserved.isEmpty ? "m.id>?" : "(m.id>? OR m.id IN (\(reservedIDs)))"
            var first = true
            try db.read("""
                SELECT DISTINCT m.id,m.subject,m.created_ts,b.program,m.topic,m.thread_id FROM messages m
                JOIN agents a ON a.id=m.sender_id JOIN message_recipients r ON r.message_id=m.id
                JOIN agents b ON b.id=r.agent_id WHERE m.project_id=? AND \(requests)
                AND a.program='cue-user' AND a.name='user' AND r.kind='to'
                AND (b.program,b.name) IN (VALUES \(recipients))
                AND m.topic LIKE 'mac-chat-%'
                AND json_extract(m.archive_metadata_json,'$.reply_to') IS NULL
                ORDER BY m.id
                """, [String(project.id), String(lane.cursor)] + identities) { row in
                guard let number = row.number(0), let title = row.string(1),
                      let agent = Agent.allCases.first(where: { $0.program == row.string(3) }) else { return }
                let topic = row.string(4)
                guard let mode = Self.chatMode(topic), !mode.isGroup || agent == mode.primary else { return }
                if mode.isConsultation { consultations[number] = mode }
                let job = reserved[number]
                let head = first && number > lane.cursor
                if head { first = false }
                let retryState = job ?? (head ? lane : nil)
                let failure = retryState?.error
                guard !inProgress.contains(number) else { return }
                let retry = failure.flatMap { _ in retryState?.retry_after }.map { Date(timeIntervalSince1970: $0) }
                let details = [failure, retry.map { String(localized: "Next retry on \($0.formatted(date: .abbreviated, time: .shortened))") }]
                    .compactMap { $0 }.joined(separator: " · ")
                let status: String
                if failure != nil { status = "retry" }
                else if job?.waiting == "references" { status = "waitingReferences" }
                else { status = "pending" }
                let source: String
                if mode.isGroup {
                    let failedAgent = retryState?.error_agent.flatMap(Agent.init(rawValue:))
                    if failure != nil, let failedAgent, mode.recipients.contains(failedAgent) {
                        source = failedAgent.rawValue
                    } else {
                        source = String(localized: "Group request")
                    }
                } else { source = agent.rawValue }
                let subject = requestTitle(title, topic: topic, project: project, thread: row.string(5))
                queue.append(ActivityEntry(id: "queue-\(number)-\(agent.rawValue)", agent: source,
                    status: status, requestID: number,
                    time: Date(timeIntervalSince1970: (row.timestamp(2) ?? 0) / 1_000_000),
                    title: subject.title, detail: details.isEmpty ? nil : details, discussion: subject.discussion))
            }
        }
        result.entries.insert(contentsOf: queue.sorted { $0.time < $1.time }, at: 0)
        let grouped = Dictionary(grouping: result.entries) { $0.requestID }
        var seen = Set<Int>()
        result.entries = result.entries.compactMap { entry in
            guard let id = entry.requestID, let mode = consultations[id] else { return entry }
            guard seen.insert(id).inserted else { return nil }
            return Self.consultation(id: id, mode: mode, entries: grouped[id] ?? [entry])
        }
    }

    private func requestTitle(_ subject: String, topic: String?, project: Project, thread: String?) -> (title: String, discussion: String?) {
        guard let topic, topic.hasPrefix("mac-chat-group-"), let thread,
              let record = storedRequests.record(topic: topic, project: project.directory, thread: thread, relay: relayDirectory)
        else { return (subject, nil) }
        let title = record.messageTitle?.trimmingCharacters(in: .whitespacesAndNewlines)
        let discussion = record.originTitle?.trimmingCharacters(in: .whitespacesAndNewlines)
        return (title.flatMap { $0.isEmpty ? nil : $0 } ?? subject,
                discussion.flatMap { $0.isEmpty || $0 == title ? nil : $0 })
    }

    private static func chatMode(_ topic: String?) -> ChatMode? {
        guard let topic, topic.hasPrefix("mac-chat-") else { return nil }
        return ChatMode(topicMode: String(topic.dropFirst("mac-chat-".count)).components(separatedBy: "--")[0])
    }

    private static func consultation(id: Int, mode: ChatMode, entries: [ActivityEntry]) -> ActivityEntry {
        let agents = mode.turns
        let names = [String(localized: "Analysis"), String(localized: "Verification"), String(localized: "Summary")]
        let first = entries[0]
        var phases = agents.enumerated().map { index, agent in
            ActivityEntry(id: "phase-\(id)-\(index)", agent: agent.rawValue, status: "pending",
                          requestID: id, time: first.time, title: names[index])
        }
        var next = 0
        // A failed attempt and its retry occupy the same phase. The primary agent
        // returns for synthesis only after the peer's verification.
        for turn in entries.filter({ !$0.id.hasPrefix("queue-") }).sorted(by: { ($0.started ?? $0.time) < ($1.started ?? $1.time) }) {
            guard let index = (next..<agents.count).first(where: { agents[$0].rawValue == turn.agent }) else { continue }
            var phase = turn
            phase.title = names[index]
            phases[index] = phase
            next = turn.status == "completed" ? index + 1 : index
        }
        let queue = entries.first { $0.id.hasPrefix("queue-") }
        let index = min(next, phases.count - 1)
        var active = phases[index]
        if let queue, active.status != "running", next < phases.count,
           queue.status == "retry" || active.started == nil {
            active = ActivityEntry(id: active.id, agent: active.agent, status: queue.status,
                                   requestID: id, time: queue.time, started: active.started,
                                   title: active.title, detail: queue.detail, tasks: active.tasks)
            phases[index] = active
        }
        let finished = next == phases.count
        let deliveryRetry = finished && queue?.status == "retry"
        var group = ActivityEntry(id: "consultation-\(id)", agent: active.agent,
                                  status: deliveryRetry ? "retry" : active.status, requestID: id,
                                  time: active.time, started: active.started, title: first.title,
                                  detail: deliveryRetry ? queue?.detail : nil, phases: phases, question: active.question)
        if deliveryRetry {
            group.summary = String(localized: "Delivering summary · Retrying")
        } else if finished {
            group.summary = String(localized: "\(mode.recipients.map(\.rawValue).formatted(.list(type: .and))) · 3 completed turns")
        } else {
            var activity = activityStatus(active.status)
            if active.status == "running" {
                if let task = active.tasks.last(where: { $0.status == "running" }) {
                    activity = task.title
                } else if active.agent == Agent.codex.rawValue,
                          let task = active.tasks.last(where: { $0.status == "completed" }) {
                    activity = String(localized: "Last action · \(task.title)")
                }
            }
            group.summary = [active.agent, active.title, activity].joined(separator: " · ")
        }
        return group
    }
}

@MainActor @Observable final class ProjectWork {
    fileprivate private(set) var directory: String?
    fileprivate private(set) var snapshot = ActivitySnapshot()
    fileprivate private(set) var sessions: ProviderSessions?
    fileprivate private(set) var loading = true
    private let store = ActivityStore()

    func watch(_ project: Project?) async {
        directory = project?.directory
        loading = true
        snapshot = ActivitySnapshot()
        sessions = nil
        guard let project else { return }
        async let providers: Void = watchSessions(project)
        while !Task.isCancelled {
            let latest = await store.snapshot(project: project, consumption: false)
            guard !Task.isCancelled else { break }
            snapshot = latest
            loading = false
            try? await Task.sleep(for: .seconds(3))
        }
        await providers
    }

    private func watchSessions(_ project: Project) async {
        while !Task.isCancelled {
            let latest = try? await LocalMail.report(ProviderSessions.self, arguments: ["--sessions", project.directory])
            guard !Task.isCancelled else { return }
            sessions = latest ?? ProviderSessions(issues: [String(localized: "Couldn’t read local sessions.")])
            try? await Task.sleep(for: .seconds(15))
        }
    }
}

struct ActivityPanel: View {
    let project: Project?
    var work: ProjectWork? = nil
    var close: (() -> Void)? = nil
    var openQuestion: ((NotificationPassage) -> Void)? = nil
    private var usageOnly: Bool { work == nil }
    @State private var snapshot = ActivitySnapshot()
    @State private var store = ActivityStore()
    @State private var account: CodexAccount?
    @State private var claudeAccount: ClaudeUsage?
    @State private var refresh = 0
    @State private var checkingAccount = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    HStack(alignment: .top) {
                        CuePageHeading(title: usageOnly ? String(localized: "Usage") : String(localized: "Activity"),
                                       context: project.map { $0.isRecentWorkspace ? $0.name : String(localized: "Project · \($0.name)") } ?? "Cue",
                                       icon: "folder-open")
                        Spacer()
                        if let close {
                            Button("Close", action: close).keyboardShortcut(.cancelAction)
                        }
                    }.padding(.bottom, 4)
                    if usageOnly { consumption } else { activity }
                    ForEach(work?.snapshot.issues ?? snapshot.issues, id: \.self) { issue in
                        Label(issue, tabler: "alert-triangle").font(.callout)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .frame(maxWidth: 850).padding(24).frame(maxWidth: .infinity)
            }
        }.background(Color("DiscussionSurface")).foregroundStyle(ReviewColor.text)
        .cueTooltips()
        .task(id: "\(project?.id ?? -1)-\(usageOnly)") {
            guard usageOnly else { return }
            snapshot = ActivitySnapshot()
            while !Task.isCancelled {
                let latest = await store.snapshot(project: project, consumption: usageOnly)
                guard !Task.isCancelled else { return }
                snapshot = latest
                try? await Task.sleep(for: .seconds(3))
            }
        }
        .task(id: usageOnly ? refresh : -1) {
            guard usageOnly else { return }
            while !Task.isCancelled {
                checkingAccount = true
                async let codexReport = LocalMail.report(CodexAccount.self)
                async let claudeReport = LocalMail.report(ClaudeUsage.self, arguments: ["--claude-usage"])
                let latest = try? await codexReport
                let claudeLatest = try? await claudeReport
                guard !Task.isCancelled else { return }
                account = latest ?? CodexAccount(windows: [], checked: Date.now.timeIntervalSince1970,
                                                 error: String(localized: "Couldn’t read Codex limits."))
                claudeAccount = claudeLatest ?? ClaudeUsage(error: String(localized: "Couldn’t read Claude limits."))
                checkingAccount = false
                try? await Task.sleep(for: .seconds(300))
            }
        }
    }

    @ViewBuilder private var activity: some View {
        if let project, let work {
            ProjectActivityView(entries: work.snapshot.entries, sessions: work.sessions, loading: work.loading,
                                journalUnavailable: !work.snapshot.issues.isEmpty, openQuestion: openQuestion)
                .id(project.id)
        } else {
            Label(String(localized: "Select a project to see its tasks."), tabler: "folder").foregroundStyle(ReviewColor.muted)
        }
    }

    @ViewBuilder private var consumption: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("Account limits").font(.title3.weight(.semibold)).accessibilityAddTraits(.isHeader)
                Spacer()
                Text("Used").font(.callout).foregroundStyle(ReviewColor.muted)
                Button { refresh += 1 } label: { TablerIcon("refresh", size: 15).frame(width: 26, height: 26) }
                    .buttonStyle(WorkspaceRowStyle()).disabled(checkingAccount)
                    .cueTooltip(String(localized: "Refresh limits")).accessibilityLabel("Refresh limits")
            }.padding(.horizontal, CueMetrics.panelInset).padding(.top, 12)
            HStack(alignment: .top, spacing: 20) {
                VStack(alignment: .leading, spacing: 8) {
                    AgentIdentityLabel(.claude).font(.body.weight(.semibold))
                    if let usage = claudeAccount, usage.error == nil {
                        if usage.windows.isEmpty {
                            Text(usage.available ? String(localized: "No usage windows reported.") : String(localized: "Limits don’t apply.")).font(.callout)
                        }
                        ForEach(usage.windows) { quota($0.bucket, percent: $0.percent, agent: .claude) }
                    } else if !snapshot.claudeLimits.isEmpty {
                        Text("Last relay update").font(.callout).foregroundStyle(ReviewColor.muted)
                        ForEach(snapshot.claudeLimits) { quota($0.title, percent: $0.percent, agent: .claude) }
                    } else {
                        Text(claudeAccount?.error ?? String(localized: "Loading account…")).font(.callout)
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
                Divider()
                VStack(alignment: .leading, spacing: 8) {
                    AgentIdentityLabel(.codex).font(.body.weight(.semibold))
                    if let account {
                        if let error = account.error { Text(error).font(.callout) }
                        else if account.windows.isEmpty { Text("No usage windows reported.").font(.callout) }
                        ForEach(account.windows) { quota($0.title, percent: $0.percent, agent: .codex) }
                    } else { Text("Loading account…").font(.callout) }
                }.frame(maxWidth: .infinity, alignment: .leading)
            }.padding(CueMetrics.panelInset)
            ReviewColor.rule
            DisclosureGroup(String(localized: "Account details")) {
                VStack(alignment: .leading, spacing: 8) {
                    AgentIdentityLabel(.claude).bold()
                    if let usage = claudeAccount { ClaudePlanLimits(usage: usage) }
                    if claudeAccount == nil || claudeAccount?.error != nil {
                        ForEach(snapshot.claudeLimits) { window in
                            QuotaRow(window: window, source: window.recorded.map { String(localized: "Claude Code event · \(date($0))") })
                        }
                    }
                    // swift-format-ignore: NeverForceUnwrap
                    Link(String(localized: "View limits on Claude"), destination: URL(string: "https://claude.ai/settings/usage")!)
                    Divider()
                    AgentIdentityLabel(.codex).bold()
                    CodexPlanLimits(account: account)
                }.frame(maxWidth: .infinity, alignment: .leading).padding(.top, 8)
            }.font(.callout).padding(.horizontal, 16).padding(.vertical, 9)
        }.cuePanel()
        if let project {
            UsageHistoryView(days: snapshot.days).id(project.id)
        } else {
            Label(String(localized: "Select a project to view its history."), tabler: "folder").foregroundStyle(ReviewColor.muted)
        }
    }

    private func quota(_ title: String, percent: Double?, agent: Agent) -> some View {
        HStack(spacing: 8) {
            Text(title).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 2)
            if let percent {
                Capsule().fill(ReviewColor.border)
                    .frame(width: 50, height: 6)
                    .overlay(alignment: .leading) {
                        Capsule().fill(agent.chartColor).frame(width: min(100, max(0, percent)) / 2)
                    }
                    .accessibilityHidden(true)
                Text((percent / 100).formatted(.percent.precision(.fractionLength(0...1)))).monospacedDigit()
                    .font(.body.weight(.medium))
                    .foregroundStyle(percent >= 100 ? ReviewColor.saffron : ReviewColor.text)
                    .fixedSize().frame(minWidth: 44, alignment: .trailing)
            } else { Text("Unavailable").foregroundStyle(ReviewColor.muted) }
        }.font(.callout).accessibilityElement(children: .combine)
    }

    private func date(_ unix: Double) -> String {
        Date(timeIntervalSince1970: unix).formatted(date: .abbreviated, time: .shortened)
    }
}

struct ConversationTasks: View {
    let project: Project?
    let messages: [Message]
    @State private var store = ActivityStore()
    @State private var snapshot: ActivitySnapshot?
    @State private var showsHistory = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Tasks in this conversation").font(.callout.weight(.semibold)).foregroundStyle(ReviewColor.muted).accessibilityAddTraits(.isHeader)
            if messages.isEmpty {
                Label(String(localized: "No tasks in this conversation."), tabler: "checklist", size: 14).foregroundStyle(ReviewColor.muted)
            } else if let snapshot {
                let current = snapshot.entries.filter(\.isCurrent)
                let history = snapshot.entries.filter { !$0.isCurrent }
                ForEach(current) { entry in SidebarRequestRow(entry: entry) }
                if current.isEmpty && snapshot.issues.isEmpty {
                    Label(String(localized: "No active tasks"), tabler: "circle-check").foregroundStyle(ReviewColor.muted)
                }
                if !history.isEmpty {
                    DisclosureGroup(isExpanded: $showsHistory) {
                        ForEach(history) { entry in ActivityEntryView(entry: entry) }
                    } label: {
                        let completed = history.filter { $0.status == "completed" }.count
                        let stopped = history.count - completed
                        let labels = [
                            completed > 0 ? String(localized: "Completed: \(completed)") : nil,
                            stopped > 0 ? String(localized: "Interrupted or failed: \(stopped)") : nil
                        ]
                        Text(labels.compactMap { $0 }.joined(separator: " · "))
                    }
                }
                ForEach(snapshot.issues, id: \.self) { Text($0).foregroundStyle(ReviewColor.muted) }
            } else {
                ProgressView("Loading tasks…").controlSize(.small)
            }
        }
        .font(.callout).padding(.vertical, 14).frame(maxWidth: .infinity, alignment: .leading)
        .task(id: messages.last?.id) {
            guard let project, !messages.isEmpty else { return }
            let ids = Set(messages.map(\.id))
            while !Task.isCancelled {
                let latest = await store.snapshot(project: project, consumption: false, requestIDs: ids, thread: messages.first?.thread)
                guard !Task.isCancelled else { return }
                snapshot = latest
                try? await Task.sleep(for: .seconds(3))
            }
        }
    }
}

struct TasksInspector: View {
    let project: Project?
    let work: ProjectWork
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let project {
                VStack(alignment: .leading, spacing: 3) {
                    Text("Project tasks").font(.headline).accessibilityAddTraits(.isHeader)
                    Text(project.name).font(.callout).foregroundStyle(ReviewColor.muted)
                }
                if project.directory == work.directory { projectTasks }
                else { ProgressView("Loading tasks…").controlSize(.small) }
            } else {
                Text("Select a project.").foregroundStyle(ReviewColor.muted)
            }
        }
        .padding(.vertical, 14).padding(.horizontal, 14)
        .frame(maxWidth: .infinity, alignment: .topLeading)
    }

    @ViewBuilder private var projectTasks: some View {
        let current = work.snapshot.entries.filter(\.isCurrent)
        let sessions = (work.sessions?.sessions ?? []).filter { $0.isBackground || !($0.tasks ?? []).isEmpty }
        let active = sessions.filter { ["running", "blocked", "pending"].contains($0.status) }
        let recorded = sessions.filter { $0.status == "recordedRunning" }
        let issues = work.snapshot.issues + (work.sessions?.issues ?? [])
        if !current.isEmpty || !active.isEmpty {
            Text(String(localized: "Running or pending (\(current.count + active.count))"))
                .font(.callout.weight(.semibold)).accessibilityAddTraits(.isHeader)
            ForEach(current) { entry in SidebarRequestRow(entry: entry) }
            ForEach(active) { session in sessionRow(session) }
        }
        if !recorded.isEmpty {
            Text("At the last update").font(.callout.weight(.semibold)).accessibilityAddTraits(.isHeader)
            ForEach(recorded) { session in sessionRow(session) }
        }
        if work.loading || work.sessions == nil {
            ProgressView("Loading tasks…").controlSize(.small)
        } else if current.isEmpty && active.isEmpty && recorded.isEmpty && issues.isEmpty {
            Label(String(localized: "No active tasks"), tabler: "circle-check").font(.callout).foregroundStyle(ReviewColor.muted)
        }
        ForEach(issues, id: \.self) { issue in
            Label(issue, tabler: "info-circle", size: 14).font(.callout).foregroundStyle(ReviewColor.muted)
        }
    }

    private func sessionRow(_ session: ProviderSessions.Session) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Label(session.title, tabler: activityIcon(session.status)).lineLimit(2).cueTooltip(session.title)
            if session.status == "recordedRunning" {
                let observed = Date(timeIntervalSince1970: session.time)
                AgentIdentityLabel(source: session.agent, title: String(localized: "\(session.agent) · Running at \(observed.formatted(date: .omitted, time: .shortened))"))
                    .font(.callout).foregroundStyle(ReviewColor.muted)
                    .cueTooltip(observed.formatted(date: .complete, time: .standard))
            } else {
                AgentIdentityLabel(source: session.agent, title: "\(session.agent) · \(activityStatus(session.status))").font(.callout).foregroundStyle(statusColor(session.status))
            }
            ForEach(session.tasks ?? []) { task in
                Label(task.title, tabler: activityIcon(task.status)).font(.callout)
                    .accessibilityValue(activityStatus(session.status == "recordedRunning" ? session.status : task.status))
            }
        }
    }
}

private struct SidebarRequestRow: View {
    let entry: ActivityEntry
    @State private var expanded = true

    @ViewBuilder var body: some View {
        if entry.phases.isEmpty && entry.tasks.isEmpty && entry.question == nil && entry.detail == nil {
            heading
        } else {
            disclosure
        }
    }

    private var disclosure: some View {
        DisclosureGroup(isExpanded: $expanded) {
            VStack(alignment: .leading, spacing: 10) {
                if entry.phases.isEmpty {
                    taskList(entry)
                } else {
                    ForEach(entry.phases) { phase in
                        VStack(alignment: .leading, spacing: 4) {
                            HStack(spacing: 7) {
                                TablerIcon(activityIcon(phase.status))
                                    .foregroundStyle(phase.status == "running" ? statusColor(phase.status) : ReviewColor.muted)
                                Text(phase.title).fontWeight(phase.status == "running" ? .semibold : .regular)
                                Spacer()
                                AgentIdentityLabel(source: phase.agent).font(.callout).foregroundStyle(ReviewColor.muted)
                            }
                            .accessibilityElement(children: .combine).accessibilityValue(activityStatus(phase.status))
                            if phase.status != "completed" { taskList(phase).padding(.leading, 20) }
                        }
                    }
                }
            }
            .font(.callout).padding(.top, 5)
            .frame(maxWidth: .infinity, alignment: .leading)
        } label: { heading }
        .padding(.bottom, 4)
    }

    private static let addressPrefix = "(?i)^@(ensemble|" + Agent.allCases.map(\.address).joined(separator: "|") + ")\\s+"

    private var heading: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(entry.title.replacingOccurrences(of: Self.addressPrefix, with: "", options: .regularExpression))
                .font(.body.weight(.semibold)).lineLimit(2).cueTooltip(entry.title)
            HStack(spacing: 5) {
                AgentIdentityLabel(source: entry.agent)
                Text("·")
                Text(activityStatus(entry.status)).foregroundStyle(statusColor(entry.status))
            }.font(.callout).foregroundStyle(ReviewColor.muted)
        }.accessibilityElement(children: .combine)
    }

    @ViewBuilder private func taskList(_ phase: ActivityEntry) -> some View {
        if let question = phase.question {
            Label(question, tabler: "hand-stop", size: 14)
                .font(.callout).foregroundStyle(ReviewColor.saffron).fixedSize(horizontal: false, vertical: true)
        }
        let tasks = phase.tasks.filter { ["running", "pending", "blocked"].contains($0.status) }
        ForEach(tasks) { task in
            VStack(alignment: .leading, spacing: 2) {
                Label(task.title, tabler: activityIcon(task.status))
                    .lineLimit(3).cueTooltip(task.title)
                Text("\(taskKind(task.kind)) · \(activityStatus(task.status))")
                    .foregroundStyle(statusColor(task.status))
            }.font(.callout).accessibilityElement(children: .combine)
        }
        if phase.status == "running", !tasks.contains(where: { $0.status == "running" }),
           let last = phase.tasks.last(where: { $0.status == "completed" }) {
            Text(String(localized: "Last action · \(last.title)")).font(.callout).foregroundStyle(ReviewColor.muted).lineLimit(2)
        }
        if let detail = phase.detail, !detail.isEmpty {
            Text(detail).font(.callout).foregroundStyle(ReviewColor.muted).lineLimit(3).cueTooltip(detail)
        }
    }


}

private struct ProjectActivityView: View {
    let entries: [ActivityEntry]
    let sessions: ProviderSessions?
    let loading, journalUnavailable: Bool
    var openQuestion: ((NotificationPassage) -> Void)?
    @State private var showEarlier = false

    var body: some View {
        let current = entries.filter { $0.isCurrent && $0.status != "blocked" }
        let waiting = entries.filter { $0.status == "blocked" }
        let stopped = entries.filter { !$0.isCurrent && $0.status != "completed" }
        let completed = entries.filter { $0.status == "completed" }
        let today = completed.filter { Calendar.current.isDateInToday($0.time) }
        let earlier = completed.filter { !Calendar.current.isDateInToday($0.time) }
        let noActivity = !loading && !journalUnavailable && entries.isEmpty
            && sessions?.sessions.isEmpty == true && sessions?.issues.isEmpty == true
        VStack(alignment: .leading, spacing: 18) {
            if loading {
                ProgressView("Loading tasks…").controlSize(.small)
            } else if noActivity {
                ContentUnavailableView {
                    Label(String(localized: "No activity yet"), tabler: "checklist", size: 28)
                } description: {
                    Text("Requests and agent sessions for this project will appear here.")
                }
                .frame(maxWidth: .infinity, minHeight: 280)
            } else {
                if !waiting.isEmpty { entrySection(String(localized: "Awaiting a reply"), waiting) }
                if !current.isEmpty || (waiting.isEmpty && !journalUnavailable) {
                    entrySection(String(localized: "Running"), current, empty: String(localized: "No active requests."))
                }
                if !stopped.isEmpty { entrySection(String(localized: "Interrupted or failed"), stopped) }
                if !today.isEmpty { entrySection(String(localized: "Completed today"), today) }
            }
            if let sessions {
                let background = sessions.sessions.filter(\.isBackground)
                if !background.isEmpty || !sessions.issues.isEmpty {
                    sessionSection(String(localized: "Background sessions"), background, issues: sessions.issues)
                }
                let interactive = sessions.sessions.filter { !$0.isBackground }
                if !interactive.isEmpty { sessionSection(String(localized: "Interactive sessions"), interactive, countAvailable: sessions.issues.isEmpty) }
            } else {
                Text("Background sessions").font(.headline).accessibilityAddTraits(.isHeader)
                ProgressView("Loading sessions…").controlSize(.small)
            }
            if !earlier.isEmpty {
                DisclosureGroup(String(localized: "Previous tasks"), isExpanded: $showEarlier) {
                    entryList(earlier)
                }
            }
        }
    }

    @ViewBuilder private func entrySection(_ title: String, _ items: [ActivityEntry], empty: String = "") -> some View {
        VStack(alignment: .leading, spacing: 8) {
            if items.isEmpty {
                Label(empty, tabler: "circle-check", size: 15).font(.callout).foregroundStyle(ReviewColor.muted)
            } else {
                sectionHeading(title, count: journalUnavailable ? nil : items.count)
                entryList(items)
            }
        }
    }

    private func entryList(_ items: [ActivityEntry]) -> some View {
        VStack(spacing: 0) {
            ForEach(items) { entry in
                if entry.id != items.first?.id { ReviewColor.rule.padding(.horizontal, CueMetrics.panelInset) }
                ActivityEntryView(entry: entry, openQuestion: openQuestion)
            }
        }.activityGroup()
    }

    private func sessionSection(_ title: String, _ items: [ProviderSessions.Session], issues: [String] = [], countAvailable: Bool = true) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            sectionHeading(title, count: countAvailable && issues.isEmpty ? items.count : nil)
            if !items.isEmpty {
                VStack(spacing: 0) {
                    ForEach(items) { session in
                        if session.id != items.first?.id { ReviewColor.rule.padding(.leading, 18) }
                        HStack(spacing: 10) {
                            if let agent = Agent(displayName: session.agent) { AgentMark(agent: agent) }
                            VStack(alignment: .leading, spacing: 3) {
                                Text(session.title).fontWeight(.medium).lineLimit(2).cueTooltip(session.title)
                                Text(session.agent).font(.callout).foregroundStyle(ReviewColor.muted)
                            }
                            Spacer()
                            Label(activityStatus(session.status), tabler: activityIcon(session.status), size: 14)
                                .font(.callout).foregroundStyle(statusColor(session.status))
                        }.padding(.horizontal, 18).padding(.vertical, 12).accessibilityElement(children: .combine)
                        .cueTooltip(Date(timeIntervalSince1970: session.time).formatted(date: .abbreviated, time: .shortened))
                    }
                }.activityGroup()
            }
            ForEach(issues, id: \.self) { issue in
                Label(issue, tabler: "info-circle", size: 14).font(.callout).foregroundStyle(ReviewColor.muted)
            }
        }
    }
    private func sectionHeading(_ title: String, count: Int?) -> some View {
        HStack(spacing: 8) {
            Text(title).font(.title3.weight(.semibold))
            if let count { Text(count, format: .number).font(.callout.monospacedDigit()).foregroundStyle(ReviewColor.muted) }
        }.accessibilityElement(children: .combine).accessibilityAddTraits(.isHeader)
    }

}

private struct ActivityEntryView: View {
    let entry: ActivityEntry
    @State private var expanded: Bool

    private let openQuestion: ((NotificationPassage) -> Void)?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(entry: ActivityEntry, openQuestion: ((NotificationPassage) -> Void)? = nil) {
        self.entry = entry
        self.openQuestion = openQuestion
        _expanded = State(initialValue: entry.status == "running" && !entry.phases.isEmpty)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if entry.phases.isEmpty && entry.tasks.isEmpty && entry.detail == nil { label.padding(.leading, 16) }
            else {
                DisclosureGroup(isExpanded: $expanded) {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(entry.phases) { phase in
                            ConsultationPhaseView(phase: phase)
                        }
                        ForEach(entry.tasks) { task in
                            Label(task.title, tabler: activityIcon(task.status))
                                .cueTooltip("\(taskKind(task.kind)) · \(activityStatus(task.status))")
                                .accessibilityLabel("\(task.title), \(activityStatus(task.status))")
                        }
                        if let detail = entry.detail { Text(detail).foregroundStyle(ReviewColor.muted).textSelection(.enabled) }
                    }.font(.callout).frame(maxWidth: .infinity, alignment: .leading)
                        .padding(12).background(ReviewColor.list, in: RoundedRectangle(cornerRadius: 7))
                        .padding(.top, 6)
                } label: { label }
            }
            if let passage = entry.questionPassage, let openQuestion {
                Button { openQuestion(passage) } label: {
                    HStack(spacing: 5) {
                        Text("Open question")
                        TablerIcon("arrow-right", size: 14)
                    }.font(.body.weight(.semibold)).padding(.horizontal, 6).frame(minHeight: 28)
                }
                .buttonStyle(WorkspaceRowStyle()).foregroundStyle(ReviewColor.saffron)
                .padding(.leading, 10).padding(.top, 4)
            }
        }.padding(.horizontal, CueMetrics.panelInset).padding(.vertical, 12)
    }

    private var label: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Text(entry.title).font(.body.weight(.semibold)).lineLimit(2).cueTooltip(entry.title)
                Spacer(minLength: 4)
                if entry.status == "completed" {
                    TablerIcon("circle-check", size: 15).foregroundStyle(ReviewColor.green)
                        .accessibilityLabel(activityStatus(entry.status))
                } else {
                    Label(entry.status == "blocked" ? String(localized: "Decision needed") : activityStatus(entry.status),
                          tabler: activityIcon(entry.status), size: 14)
                        .font(.callout).foregroundStyle(statusColor(entry.status)).fixedSize()
                }
            }
            AgentIdentityLabel(source: entry.agent, title: subtitle).font(.callout).foregroundStyle(ReviewColor.muted)
                .contentTransition(reduceMotion ? .identity : .opacity)
                .animation(reduceMotion ? nil : CueMotion.status, value: subtitle)
            if let question = entry.question {
                Text(question).font(.body).foregroundStyle(ReviewColor.text).fixedSize(horizontal: false, vertical: true).padding(.top, 3)
            }
            if !entry.isCurrent {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 8) { historyMetadata }
                    VStack(alignment: .leading, spacing: 3) { historyMetadata }
                }
                .font(.callout).foregroundStyle(ReviewColor.muted)
            }
        }
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder private var historyMetadata: some View {
        if let discussion = entry.discussion { Text(discussion).lineLimit(2).cueTooltip(discussion) }
        Text(entry.time, format: .dateTime.day().month(.abbreviated).hour().minute())
            .monospacedDigit().cueTooltip(entry.time.formatted(date: .complete, time: .standard))
        if let id = entry.requestID, entry.status != "completed" {
            Text(String(localized: "Request #\(id)")).monospacedDigit()
        }
    }

    private var subtitle: String {
        if let summary = entry.summary { return summary }
        if let task = entry.tasks.last(where: { $0.status == "running" }) { return entry.agent + " · " + task.title }
        if entry.status == "running", let start = entry.started {
            return String(localized: "\(entry.agent) · Since \(start.formatted(date: .omitted, time: .shortened))")
        }
        return entry.agent
    }
}

private struct ConsultationPhaseView: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let phase: ActivityEntry
    @State private var expanded: Bool

    init(phase: ActivityEntry) {
        self.phase = phase
        _expanded = State(initialValue: phase.status == "running")
    }

    var body: some View {
        if phase.tasks.isEmpty && phase.detail == nil {
            heading.padding(.leading, 14)
        } else {
            DisclosureGroup(isExpanded: $expanded) {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(phase.tasks) { task in
                        Label(task.title, tabler: activityIcon(task.status))
                            .accessibilityValue(activityStatus(task.status))
                    }
                    if let detail = phase.detail { Text(detail).foregroundStyle(ReviewColor.muted) }
                }.frame(maxWidth: .infinity, alignment: .leading).padding(.vertical, 4)
            } label: { heading }
            .onChange(of: phase.status) { _, status in
                if status == "running" { expanded = true }
            }
        }
    }

    private var heading: some View {
        HStack {
            TablerIcon(activityIcon(phase.status), size: 14)
            AgentIdentityLabel(source: phase.agent, title: "\(phase.title) · \(phase.agent)")
            Spacer()
            Text(activityStatus(phase.status)).font(.callout)
                .foregroundStyle(phase.status == "running" ? ReviewColor.saffron : statusColor(phase.status))
                .contentTransition(reduceMotion ? .identity : .opacity)
                .animation(reduceMotion ? nil : CueMotion.status, value: phase.status)
        }
    }
}

func statusColor(_ status: String) -> Color {
    switch status {
    case "running", "blocked", "retry": ReviewColor.saffron
    case "completed", "answered": ReviewColor.green
    case "failed": .red
    default: ReviewColor.muted
    }
}

func activityStatus(_ value: String) -> String {
    switch value {
    case "pending": String(localized: "Pending")
    case "blocked": String(localized: "Action required")
    case "waitingReferences": String(localized: "Waiting for a conversation reply")
    case "idle": String(localized: "Idle")
    case "unknown": String(localized: "Status unavailable")
    case "running": String(localized: "Running")
    case "recordedRunning": String(localized: "Running at last update")
    case "retry": String(localized: "Retrying")
    case "failed": String(localized: "Failed")
    case "interrupted": String(localized: "Interrupted")
    case "cancelled": String(localized: "Canceled")
    case "answered": String(localized: "Answered")
    case "completed": String(localized: "Completed")
    default: value
    }
}

func activityIcon(_ value: String) -> String {
    switch value {
    case "pending", "waitingReferences": "clock"
    case "blocked": "hand-stop"
    case "idle": "player-pause"
    case "running": "loader-2"
    case "recordedRunning": "clock"
    case "retry": "refresh"
    case "failed": "alert-circle"
    case "interrupted", "cancelled": "player-pause"
    case "completed", "answered": "circle-check"
    default: "circle"
    }
}

private func taskKind(_ kind: String) -> String {
    switch kind {
    case "todo": String(localized: "Step")
    case "background": String(localized: "Background")
    case "tool": String(localized: "Tool")
    default: kind
    }
}

private extension View {
    func activityGroup() -> some View {
        frame(maxWidth: .infinity, alignment: .leading)
            .background(ReviewColor.panel, in: RoundedRectangle(cornerRadius: CueMetrics.panelRadius))
    }

}

private extension Agent {
    var chartColor: Color {
        switch self {
        case .claude: ReviewColor.claudeSeries
        case .codex: ReviewColor.codexSeries
        default: ReviewColor.muted
        }
    }
}

private struct UsageSwatch: View {
    let agent: Agent

    var body: some View {
        Rectangle().fill(agent.chartColor).overlay {
            if agent == .codex {
                Canvas { context, size in
                    var lines = Path()
                    for x in stride(from: -size.height, through: size.width, by: 6) {
                        lines.move(to: CGPoint(x: x, y: size.height))
                        lines.addLine(to: CGPoint(x: x + size.height, y: 0))
                    }
                    context.stroke(lines, with: .color(.black.opacity(0.35)), lineWidth: 1)
                }
            }
        }.clipped().accessibilityHidden(true)
    }
}

private struct UsageHistoryView: View {
    let days: [UsageDay]
    @State private var period = 7
    @State private var selection: Date?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private func tokens(_ day: UsageDay, _ agent: Agent) -> Int {
        day.counts[agent]?.total ?? 0
    }

    var body: some View {
        let visible = Array(days.suffix(period))
        let selected = visible.first { $0.date == selection }
        let detail = selected.map { [$0] } ?? visible
        let counts = Dictionary(uniqueKeysWithValues: Agent.collaborators.map { agent in
            (agent, detail.compactMap { $0.counts[agent] }.reduce(TokenCount(), +))
        })
        let total = counts.values.reduce(TokenCount(), +)
        VStack(alignment: .leading, spacing: 12) {
            ViewThatFits(in: .horizontal) {
                HStack { heading; Spacer(); periodPicker }
                VStack(alignment: .leading, spacing: 10) { heading; periodPicker }
            }
            if visible.contains(where: \.hasMeasurements) {
                HStack(spacing: 16) {
                    ForEach(Agent.collaborators) { agent in
                        HStack(spacing: 5) { UsageSwatch(agent: agent).frame(width: 14, height: 8); AgentIdentityLabel(agent, size: 12) }
                    }
                }.font(.callout).foregroundStyle(ReviewColor.muted)
                graph(visible, selected: selected)
                ReviewColor.rule
                let range = HStack(spacing: CueMetrics.rowSpacing) {
                    if let selected {
                        Text(selected.date.formatted(.dateTime.weekday(.wide).day().month(.wide)))
                        Button("Entire period") { selection = nil }
                            .buttonStyle(.link).foregroundStyle(ReviewColor.saffron)
                    } else if let start = visible.first, let end = visible.last, start.date != end.date {
                        Text(start.date.formatted(.dateTime.day().month(.abbreviated)) + " – "
                            + end.date.formatted(.dateTime.day().month(.abbreviated)))
                    } else {
                        Text("Today")
                    }
                }.font(.headline)
                let amount = Text(String(localized: "\(total.total.formatted()) tokens"))
                    .font(.title2.weight(.semibold)).monospacedDigit()
                ViewThatFits(in: .horizontal) {
                    HStack {
                        range
                        Spacer()
                        if total.measured > 0 { amount }
                    }
                    VStack(alignment: .leading, spacing: 6) {
                        range
                        if total.measured > 0 { amount }
                    }
                }
                ViewThatFits(in: .horizontal) {
                    breakdown(counts, total: total.total, compact: false)
                    breakdown(counts, total: total.total, compact: true)
                }
                if total.measured == 0 {
                    Label(String(localized: "No token measurements for this day."), tabler: "chart-bar", size: 15).font(.callout).foregroundStyle(ReviewColor.muted)
                } else if total.attempts > total.measured {
                    Text(String(localized: "Measured \(total.measured) of \(total.attempts) runs."))
                        .font(.callout).foregroundStyle(ReviewColor.muted)
                }
            } else if !visible.isEmpty {
                Label(String(localized: "No token measurements for this period."), tabler: "chart-bar", size: 15)
                    .font(.callout).foregroundStyle(ReviewColor.muted).padding(.vertical, 10)
            }
        }.padding(CueMetrics.panelInset)
            .background(ReviewColor.panel, in: RoundedRectangle(cornerRadius: CueMetrics.panelRadius))
            .onChange(of: period) { selection = nil }
    }

    private var heading: some View {
        Text("Project usage").font(.title3.weight(.semibold)).accessibilityAddTraits(.isHeader)
    }

    private var periodPicker: some View {
        Picker("Period", selection: $period) {
            Text("Today").tag(1)
            ForEach([7, 15, 30], id: \.self) { Text(String(localized: "\($0) d")).tag($0) }
        }.pickerStyle(.segmented).fixedSize().labelsHidden().accessibilityLabel("Period")
    }

    private func breakdown(_ counts: [Agent: TokenCount], total: Int, compact: Bool) -> some View {
        Grid(alignment: .trailing, horizontalSpacing: 14, verticalSpacing: 9) {
            if !compact {
                GridRow {
                    Text("Agent").gridColumnAlignment(.leading)
                    Text("Input"); Text("Output"); Text("Total"); Text("Share")
                }.font(.callout).foregroundStyle(ReviewColor.muted)
            }
            ForEach(Agent.collaborators) { agent in
                let count = counts[agent] ?? TokenCount()
                let share = total > 0 && count.measured > 0
                    ? (Double(count.total) / Double(total)).formatted(.percent.precision(.fractionLength(0...1))) : "—"
                let input = count.measured > 0 ? count.input.formatted() : "—"
                let output = count.measured > 0 ? count.output.formatted() : "—"
                let amount = count.measured > 0 ? count.total.formatted() : "—"
                GridRow {
                    HStack(spacing: 6) {
                        UsageSwatch(agent: agent).frame(width: 11, height: 8)
                        AgentIdentityLabel(agent, size: 12)
                        Spacer(minLength: 0)
                    }
                    if !compact { Text(input); Text(output) }
                    Text(amount).fontWeight(.medium)
                    Text(share)
                }
                .accessibilityElement(children: .combine)
                .accessibilityLabel(String(localized: "\(agent.rawValue), input \(input), output \(output), total \(amount), share \(share)"))
                if compact {
                    HStack {
                        Text("Input"); Text(input)
                        Spacer()
                        Text("Output"); Text(output)
                    }
                    .gridCellColumns(3).font(.callout).foregroundStyle(ReviewColor.muted).accessibilityHidden(true)
                }
            }
        }.monospacedDigit()
    }

    private func graph(_ days: [UsageDay], selected: UsageDay?) -> some View {
        let peak = max(1, days.map { tokens($0, .claude) + tokens($0, .codex) }.max() ?? 0)
        return VStack(spacing: 4) {
            HStack(alignment: .bottom, spacing: 0) {
                ForEach(days) { day in
                    let claude = tokens(day, .claude), codex = tokens(day, .codex)
                    let active = selected?.date == day.date
                    let label = day.date.formatted(.dateTime.weekday(.wide).day().month(.wide))
                    let measures = Agent.collaborators.map { agent in
                        let count = day.counts[agent]
                        let amount = (count?.measured ?? 0) > 0 ? String(localized: "\(count?.total ?? 0) tokens") : String(localized: "no measurements")
                        return agent.rawValue + " · " + amount
                    }.joined(separator: ", ")
                    Button {
                        selection = active ? nil : day.date
                    } label: {
                        ZStack(alignment: .bottom) {
                            RoundedRectangle(cornerRadius: 4)
                                .fill(active ? ReviewColor.selected : .clear)
                                .animation(reduceMotion ? nil : CueMotion.feedback, value: active)
                            VStack(spacing: 0) {
                                UsageSwatch(agent: .claude).frame(height: 92 * CGFloat(claude) / CGFloat(peak))
                                UsageSwatch(agent: .codex).frame(height: 92 * CGFloat(codex) / CGFloat(peak))
                            }
                            .clipShape(RoundedRectangle(cornerRadius: 2))
                            .frame(maxWidth: 30).padding(.horizontal, days.count > 15 ? 2 : 4)
                            if claude + codex == 0 && day.hasMeasurements {
                                Capsule().fill(ReviewColor.muted).frame(width: 5, height: 2)
                            }
                        }.overlay(alignment: .bottom) { if active { Rectangle().fill(ReviewColor.saffron).frame(height: 3) } }.frame(maxWidth: .infinity).frame(height: 100).contentShape(Rectangle())
                    }
                    .buttonStyle(WorkspaceRowStyle())
                    .accessibilityLabel(label)
                    .accessibilityValue(measures)
                    .accessibilityAddTraits(active ? .isSelected : [])
                    .cueTooltip(label + " · " + measures)
                }
            }.overlay(alignment: .bottom) { Divider().allowsHitTesting(false) }
            HStack {
                if let first = days.first { Text(first.date.formatted(.dateTime.day().month(.abbreviated))) }
                Spacer()
                if days.count > 1, let last = days.last { Text(last.date.formatted(.dateTime.day().month(.abbreviated))) }
            }.font(.subheadline).foregroundStyle(ReviewColor.muted)
        }
    }
}

extension LocalMail {
    static func latestCodexReply(project: Project, messageIDs: [Int]) async throws -> CodexReplyUsage? {
        guard !messageIDs.isEmpty else { return nil }
        let file = relay.appending(path: "runtime.sqlite3")
        guard FileManager.default.fileExists(atPath: file.path) else { return nil }
        let db = try ActivityDatabase(file: file)
        var result: CodexReplyUsage?
        let ids = messageIDs.map(String.init).joined(separator: ",")
        try db.read("""
            SELECT input_tokens, output_tokens, cached_tokens, model FROM turns
            WHERE project=? AND agent='Codex' AND status='completed' AND receipt=0 AND request_id IN (\(ids))
            ORDER BY updated DESC, rowid DESC LIMIT 1
            """, [project.directory]) { row in
                guard let input = row.number(0), let output = row.number(1) else { return }
                result = CodexReplyUsage(input: input, output: output, cached: row.number(2), model: row.string(3))
            }
        return result
    }
}
