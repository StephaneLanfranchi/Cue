import Foundation
import SQLite3

extension Agent {
    // Only compiled catalog constants enter the mailbox filters.
    fileprivate static let mailboxPrograms = (allCases.map(\.program) + ["cue-user"]).map { "'\($0)'" }.joined(separator: ",")
    fileprivate static let byProgram = Dictionary(uniqueKeysWithValues: allCases.map { ($0.program, $0) })
    static let collaborators: [Agent] = [.claude, .codex]
    var peer: Self? {
        guard Self.collaborators.contains(self) else { return nil }
        return Self.collaborators.first { $0 != self }
    }
}

struct ChatMode: RawRepresentable, Hashable {
    let rawValue: String
    let turns: [Agent]
    private static let legacy: [String: [Agent]] = [
        "claude": [.claude], "codex": [.codex], "duo": [.claude, .codex], "duo-codex": [.codex, .claude],
        "consult-claude": [.claude, .codex, .claude], "consult-codex": [.codex, .claude, .codex]
    ]

    /// Decodes the compact recipient list stored with a conversation.
    init?(topicMode: String) {
        let suffix = topicMode.dropFirst("group-".count)
        if topicMode.hasPrefix("group-"), let first = suffix.first, first.isNumber {
            let members = suffix.compactMap { code in Agent.allCases.first { $0.topicCode == code } }
            guard members.count >= 2, members.count == suffix.count,
                  Agent.allCases.filter(members.contains) == members else { return nil }
            self.init(recipients: members)
        } else {
            self.init(rawValue: topicMode)
        }
    }

    init?(rawValue: String) {
        if let legacyTurns = Self.legacy[rawValue] {
            turns = legacyTurns
        } else if rawValue.hasPrefix("consult-") {
            let codes = rawValue.dropFirst("consult-".count)
            guard codes.count == 2,
                  let lead = Agent.allCases.first(where: { $0.topicCode == codes.first }),
                  let peer = Agent.allCases.first(where: { $0.topicCode == codes.last }),
                  lead != peer else { return nil }
            turns = [lead, peer, lead]
        } else if let agent = Agent.allCases.first(where: { rawValue == "address-" + $0.address }) {
            turns = [agent]
        } else {
            let ids = rawValue.dropFirst("group-".count).split(separator: "+")
            let members = Agent.allCases.filter { ids.contains(Substring($0.address)) }
            guard members.count > 1, rawValue == Self.groupKey(members) else { return nil }
            turns = members
        }
        self.rawValue = rawValue
    }

    private static func groupKey(_ members: [Agent]) -> String {
        "group-" + members.map { $0.address }.joined(separator: "+")
    }

    init(addressing agent: Agent) {
        // swift-format-ignore: NeverForceUnwrap
        self.init(rawValue: "address-" + agent.address)!
    }

    init?(recipients: [Agent]) {
        let members = Agent.allCases.filter(recipients.contains)
        guard let first = members.first else { return nil }
        if members.count == 1 { self.init(addressing: first) }
        else { self.init(rawValue: Self.groupKey(members)) }
    }

    var primary: Agent { turns[0] }
    var replies: Int { turns.count }
    var recipients: [Agent] { Agent.allCases.filter(turns.contains) }
    var isGroup: Bool { rawValue.hasPrefix("group-") }
    var isConsultation: Bool { rawValue.hasPrefix("consult-") }
    var reviewer: Agent? { isConsultation ? turns[1] : nil }
    var receiptReader: Agent? { rawValue.hasPrefix("address-") ? primary.peer : nil }
}

struct Project: Identifiable, Equatable {
    let id: Int
    let directory: String
    var folderURL: URL { URL(filePath: directory).resolvingSymlinksInPath() }
    var isRecentWorkspace: Bool { directory == LocalMail.recentDirectory.path }
    var name: String { isRecentWorkspace ? String(localized: "No project") : folderURL.lastPathComponent }
}

enum Location: Hashable, Codable {
    case project(Int)
    case thread(Int, String)
    case recent(String)
    var pinKey: String {
        switch self {
        case .recent(let thread): "recent/\(thread)"
        case .project(let id): "p/\(id)"
        case .thread(let project, let thread): "t/\(project)/\(thread)"
        }
    }
    var projectID: Int? {
        switch self {
        case .recent: nil
        case .project(let id), .thread(let id, _): id
        }
    }
}

struct Message: Identifiable, Equatable {
    let id: Int
    let projectID: Int
    let thread: String
    let subject: String
    let body: String
    let author: String
    let date: Date
    let parent: Int?
    let readerConfirmed: Bool
    let mode: ChatMode?
    var location: Location { .thread(projectID, thread) }
    var references: [DiscussionReference] = []
    var prerequisites: [String: [String]] = [:]
    var deliveryOrder: [Agent] = []
    var progressOrder: [Agent] {
        guard mode?.isGroup == true, deliveryOrder.isEmpty else { return deliveryOrder }
        // Older messages have no saved order. Keep the first occurrence of each mention.
        var seen = Set<Agent>()
        return ComposerToken.addressees(in: body).filter { seen.insert($0).inserted }
    }
    var skillNames: [Agent: String] = [:]
    var peerRecipient: Agent?
    var delegationOrigin: Int?
    var peerFailure: String?
    var isTask = false
    var fromUser: Bool { author == "Vous" || author == "You" }
    var displayAuthor: String { fromUser ? String(localized: "You") : author }
}

struct Conversation: Identifiable {
    let id: Location
    let messages: [Message]
    let lastActivity: Date
    var pendingDecisions = 0
    var pending: Bool { pendingRequest { _ in true } != nil }

    func pendingRequest(where include: (Message) -> Bool) -> Int? {
        var children: [Int: [(id: Int, author: String)]] = [:]
        for message in messages {
            guard let parent = message.parent else { continue }
            children[parent, default: []].append((message.id, message.author))
        }
        for question in messages.reversed() where question.parent == nil && question.delegationOrigin == nil
            && question.peerFailure == nil && include(question) {
            if let mode = question.mode, mode.isGroup {
                let authors = Set(children[question.id, default: []].map(\.author))
                if !mode.recipients.allSatisfy({ authors.contains($0.rawValue) }) { return question.id }
                continue
            }
            var parent = question.id
            for _ in 0..<(question.mode?.replies ?? 1) {
                guard let next = children[parent]?.first?.id else { return question.id }
                parent = next
            }
        }
        return nil
    }
}

struct MailError: LocalizedError {
    let errorDescription: String?
    init(_ description: String) { errorDescription = description }
}

struct ModelOption: Identifiable, Hashable, Codable {
    let id: String
    let title: String
}

enum LocalMail {
    static let home = FileManager.default.homeDirectoryForCurrentUser
    static let recentDirectory = URL.applicationSupportDirectory.appending(path: "Cue/Discussions", directoryHint: .isDirectory).resolvingSymlinksInPath().standardizedFileURL
    static let relay = URL.applicationSupportDirectory.appending(path: "Cue/Relay", directoryHint: .isDirectory)

    static let mailbox = relay.appending(path: "mailbox.sqlite3")
    static let scripts = Bundle.main.bundleURL.appending(path: "Contents/Resources/Relay")

    static func openForReading(_ file: URL) throws -> OpaquePointer {
        // Apple SQLite needs write access to recreate missing WAL sidecars. Keep the
        // connection query-only and never create a missing database.
        var db: OpaquePointer?
        if sqlite3_open_v2(file.path, &db, SQLITE_OPEN_READWRITE, nil) != SQLITE_OK {
            sqlite3_close(db)
            db = nil
            guard sqlite3_open_v2(file.path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else {
                sqlite3_close(db)
                throw MailError(String(localized: "The local database is unavailable."))
            }
        }
        guard let db, sqlite3_exec(db, "PRAGMA query_only=ON", nil, nil, nil) == SQLITE_OK else {
            sqlite3_close(db)
            throw MailError(String(localized: "Unable to open conversations for reading."))
        }
        return db
    }

    static var processEnvironment: [String: String] {
        var environment = ProcessInfo.processInfo.environment
        environment["CUE_LANGUAGE"] = Bundle.main.preferredLocalizations.first ?? "en"
        return environment
    }

    static let executablePath = ([home.appending(path: ".local/bin").path, "/opt/homebrew/bin", "/usr/local/bin",
                                  "/usr/bin", "/bin", "/usr/sbin", "/sbin"] +
                                 (ProcessInfo.processInfo.environment["PATH"] ?? "").components(separatedBy: ":"))
        .filter { $0.hasPrefix("/") }.joined(separator: ":")

    // Finder and an interactive shell can expose different Python installations.
    static let python = findPython(in: (ProcessInfo.processInfo.environment["PATH"] ?? "") + ":" +
                                   executablePath + ":/Library/Frameworks/Python.framework/Versions/Current/bin")

    static func findPython(in searchPath: String) -> Result<URL, MailError> {
        var checked = Set<String>()
        for directory in searchPath.split(separator: ":") where directory.hasPrefix("/") {
            let url = URL(filePath: String(directory)).appending(path: "python3")
            guard checked.insert(url.path).inserted, FileManager.default.isExecutableFile(atPath: url.path) else { continue }
            let probe = Process()
            probe.executableURL = url
            probe.arguments = ["-IB", "-c", "import sqlite3, sys, tomllib; sys.exit(sys.version_info < (3, 11))"]
            probe.standardInput = FileHandle.nullDevice
            probe.standardOutput = FileHandle.nullDevice
            probe.standardError = FileHandle.nullDevice
            do { try probe.run() } catch { continue }
            probe.waitUntilExit()
            if probe.terminationStatus == 0 { return .success(url) }
        }
        return .failure(MailError(String(localized: "Install Python 3.11 or later from python.org or with Homebrew, then restart Cue.")))
    }

    /// Runs a local reporting helper and decodes its JSON response.
    static func report<T: Decodable>(_ type: T.Type, arguments: [String] = [], searchPath: String = LocalMail.executablePath, helper: URL? = nil) async throws -> T {
        let process = Process(), output = Pipe()
        process.executableURL = try LocalMail.python.get()
        process.arguments = ["-IB", (helper ?? scripts.appending(path: "agents/account_status.py")).path] + arguments
        var env = processEnvironment
        env["PATH"] = searchPath
        process.environment = env
        process.currentDirectoryURL = relay
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        try process.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return try JSONDecoder().decode(type, from: data)
    }
}

struct Snapshot: Equatable {
    var projects: [Project] = []
    var messages: [Message] = []
    var decisionsByRequest: [Int: Int] = [:]
}

struct StoredRequests {
    struct ReferenceTicket: Decodable {
        let project, thread: String
        let references: [DiscussionReference]
        let prerequisites: [String: [String]]?
        let deliveryOrder: [String]?
        let messageBody, messageTitle, originTitle: String?
        let skillNames: [String: String]?
    }
    private var referenceTickets: [String: ReferenceTicket] = [:]

    mutating func record(topic: String, project: String?, thread: String, relay: URL = LocalMail.relay) -> ReferenceTicket? {
        let parts = topic.components(separatedBy: "--")
        guard parts.count == 2 || (parts.count == 3 && parts[2] == "ref1"), parts[1].count == 32,
              parts[1].allSatisfy(\.isHexDigit) else { return nil }
        let ticket = parts[1]
        if referenceTickets[ticket] == nil,
           let data = try? Data(contentsOf: relay.appending(path: "send-" + ticket + ".json")) {
            referenceTickets[ticket] = try? JSONDecoder().decode(ReferenceTicket.self, from: data)
        }
        guard let record = referenceTickets[ticket], project == record.project, thread == record.thread else { return nil }
        return record
    }

}

actor Mailbox {
    private var storedRequests = StoredRequests()

    func snapshot() throws -> Snapshot {
        let db = try LocalMail.openForReading(LocalMail.mailbox)
        defer { sqlite3_close(db) }
        sqlite3_busy_timeout(db, 1500)
        func rows(_ sql: String, _ read: (OpaquePointer?) -> Void) throws {
            var statement: OpaquePointer?
            defer { sqlite3_finalize(statement) }
            guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
                throw MailError(String(localized: "Unable to read Cue conversations."))
            }
            var step = sqlite3_step(statement)
            while step == SQLITE_ROW { read(statement); step = sqlite3_step(statement) }
            guard step == SQLITE_DONE else { throw MailError(String(localized: "Reading was interrupted. Retrying…")) }
        }
        var snapshot = Snapshot()
        try rows("SELECT id,human_key FROM projects ORDER BY human_key COLLATE NOCASE") { row in
            snapshot.projects.append(Project(id: Int(sqlite3_column_int64(row, 0)), directory: String(cString: sqlite3_column_text(row, 1))))
        }
        var requestIndexByTicket: [String: Int] = [:]
        let directories = Dictionary(uniqueKeysWithValues: snapshot.projects.map { ($0.id, $0.directory) })
        try rows("""
            SELECT m.id,m.project_id,coalesce(nullif(m.thread_id,''),cast(m.id as text)),
            m.subject,m.body_md,a.program,m.created_ts,json_extract(m.archive_metadata_json,'$.reply_to'),coalesce(m.topic,''),
            EXISTS (SELECT 1 FROM message_recipients receipt JOIN agents reader ON reader.id=receipt.agent_id
              WHERE receipt.message_id=m.id AND reader.program IN ('claude-code','codex-cli')
              AND reader.id<>m.sender_id AND receipt.read_ts IS NOT NULL),
            json_extract(m.archive_metadata_json,'$.cue_request'),f.detail,json_extract(m.archive_metadata_json,'$.cue_intent')='task'
            FROM messages m JOIN agents a ON a.id=m.sender_id
            LEFT JOIN peer_failures f ON f.request_id=m.id
            WHERE a.program IN (\(Agent.mailboxPrograms))
            AND coalesce(m.topic,'') <> 'cue-system'
            AND EXISTS (SELECT 1 FROM message_recipients r JOIN agents b ON b.id=r.agent_id
              WHERE m.id=r.message_id AND r.kind='to' AND b.id<>a.id AND b.program IN (\(Agent.mailboxPrograms)))
            ORDER BY m.id
            """) { row in
            func text(_ i: Int32) -> String { String(cString: sqlite3_column_text(row, i)) }
            func number(_ i: Int32) -> Int { Int(sqlite3_column_int64(row, i)) }
            let program = text(5)
            let author = Agent.byProgram[program]?.rawValue ?? "You"
            let topic = text(8)
            if program == "cue-user", topic.hasSuffix("--ref1") {
                let parts = topic.components(separatedBy: "--")
                if parts.count == 3 { requestIndexByTicket[parts[1]] = snapshot.messages.count }
            }
            let stored = program == "cue-user" && topic.hasPrefix("mac-chat-")
                ? storedRequests.record(topic: topic, project: directories[number(1)], thread: text(2)) : nil
            snapshot.messages.append(Message(id: number(0), projectID: number(1), thread: text(2), subject: stored?.messageTitle ?? text(3),
                body: stored?.messageBody ?? text(4), author: author, date: Date(timeIntervalSince1970: Double(number(6)) / 1_000_000),
                parent: sqlite3_column_type(row, 7) == SQLITE_NULL ? nil : number(7),
                readerConfirmed: number(9) != 0, mode: ChatMode(topicMode: String(topic.components(separatedBy: "--")[0].dropFirst("mac-chat-".count))), references: stored?.references ?? [], prerequisites: stored?.prerequisites ?? [:],
                deliveryOrder: (stored?.deliveryOrder ?? []).compactMap { address in Agent.allCases.first { $0.address == address } },
                skillNames: Dictionary(uniqueKeysWithValues: (stored?.skillNames ?? [:]).compactMap { key, name in
                    Agent(rawValue: key).map { ($0, name) }
                }), peerRecipient: topic.hasPrefix("cue-peer-") ? Agent(rawValue: author)?.peer : nil,
                delegationOrigin: sqlite3_column_type(row, 10) == SQLITE_NULL ? nil : number(10),
                peerFailure: sqlite3_column_type(row, 11) == SQLITE_NULL ? nil : text(11), isTask: number(12) != 0))
        }
        if !requestIndexByTicket.isEmpty {
            var replies: [Int: [Message]] = [:]
            for message in snapshot.messages {
                if let parent = message.parent { replies[parent, default: []].append(message) }
            }
            for i in snapshot.messages.indices {
                for j in snapshot.messages[i].references.indices {
                    let ref = snapshot.messages[i].references[j]
                    guard let agent = ref.replyAgent else { continue }
                    if let ticket = ref.deliveryTicket, let index = requestIndexByTicket[ticket] {
                        snapshot.messages[i].references[j].response = replies[snapshot.messages[index].id]?.first { $0.author == agent.rawValue }?.body
                    }
                    if let ticket = ref.followUpTicket, let index = requestIndexByTicket[ticket] {
                        let question = snapshot.messages[index]
                        snapshot.messages[i].references[j].followUpQuestion = question.body
                        snapshot.messages[i].references[j].followUpResponse = replies[question.id]?.first { $0.author == agent.rawValue }?.body
                    }
                }
            }
        }
        // The activity journal is optional. Its absence must not prevent reading the mailbox.
        snapshot.decisionsByRequest = (try? pendingDecisions()) ?? [:]
        return snapshot
    }

    private func pendingDecisions() throws -> [Int: Int] {
        let file = LocalMail.relay.appending(path: "runtime.sqlite3")
        guard FileManager.default.fileExists(atPath: file.path) else { return [:] }
        let journal = try ActivityDatabase(file: file)
        var counts: [Int: Int] = [:]
        try journal.read("""
            SELECT t.request_id, count(*) FROM chat_questions q
            JOIN turns t ON t.id = q.turn_id
            WHERE q.response IS NULL AND t.status = 'blocked' AND t.receipt = 0
            GROUP BY t.request_id
            """) { row in
            if let id = row.number(0) { counts[id] = row.number(1) }
        }
        return counts
    }

    func command(_ command: String, values: [String: String]) throws {
        let process = Process()
        process.executableURL = try LocalMail.python.get()
        process.arguments = ["-IB", LocalMail.scripts.appending(path: "mailbox_relay.py").path, command]
        var env = LocalMail.processEnvironment
        env["PATH"] = LocalMail.executablePath
        process.environment = env
        let input = Pipe(), errors = Pipe()
        process.standardInput = input
        process.standardError = errors
        process.standardOutput = FileHandle.nullDevice
        let data = try JSONEncoder().encode(values)
        try process.run()
        try input.fileHandleForWriting.write(contentsOf: data)
        try input.fileHandleForWriting.close()
        let diagnostic = errors.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        if process.terminationStatus != 0 {
            let detail = String(decoding: diagnostic, as: UTF8.self).split(separator: "\n").last.map(String.init)
            throw MailError(detail ?? String(localized: "Cue is unavailable."))
        }
    }

    func relayError(projectID: Int?) -> String? {
        guard let projectID else { return nil }
        let file = LocalMail.relay.appending(path: "project-\(projectID).chat.json")
        guard let data = try? Data(contentsOf: file),
              let state = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let error = state["error"] as? String else { return nil }
        return String(localized: "Retrying automatically. \(error)")
    }
}
