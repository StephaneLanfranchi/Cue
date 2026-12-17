import Foundation
@testable import Cue

@main
struct DiscussionModelTests {
    private static let first = Location.thread(42, "first")
    private static let second = Location.thread(42, "second")
    private static let project = Location.project(42)
    private static let created = Location.thread(42, "created")
    private static let files = FileManager.default

    @MainActor static func main() async throws {
        let arguments = CommandLine.arguments
        if arguments.count == 1 {
            let home = files.temporaryDirectory.appending(path: "cue-model-test-" + UUID().uuidString)
            try files.createDirectory(at: home, withIntermediateDirectories: false)
            defer { try? files.removeItem(at: home) }
            let suite = "org.cue.tests." + UUID().uuidString
            for phase in ["write", "restart"] {
                let process = Process()
                process.executableURL = URL(filePath: arguments[0])
                process.arguments = [phase, home.path, suite]
                var environment = ProcessInfo.processInfo.environment
                environment["CFFIXED_USER_HOME"] = home.path
                environment["HOME"] = home.path
                process.environment = environment
                try process.run()
                process.waitUntilExit()
                precondition(process.terminationStatus == 0, "Failed phase: " + phase)
            }
            return
        }

        let home = URL(filePath: arguments[2])
        precondition(LocalMail.home.resolvingSymlinksInPath().path == home.resolvingSymlinksInPath().path)
        precondition(LocalMail.processEnvironment["CUE_LANGUAGE"] == (Bundle.main.preferredLocalizations.first ?? "en"))
        let expectedMailbox = home.appending(path: "Library/Application Support/Cue/Relay/mailbox.sqlite3")
        precondition(LocalMail.mailbox.resolvingSymlinksInPath().path == expectedMailbox.resolvingSymlinksInPath().path)
        let defaults = UserDefaults(suiteName: arguments[3])!
        let inbox = Inbox(defaults: defaults)
        if arguments[1] == "write" {
            try files.createDirectory(at: LocalMail.relay, withIntermediateDirectories: true)
            let pythonBin = home.appending(path: "Custom Python/bin")
            try files.createDirectory(at: pythonBin, withIntermediateDirectories: true)
            let python = pythonBin.appending(path: "python3")
            try files.createSymbolicLink(at: python, withDestinationURL: try LocalMail.python.get())
            let incompatibleBin = home.appending(path: "Incompatible/bin")
            try files.createDirectory(at: incompatibleBin, withIntermediateDirectories: true)
            try files.createSymbolicLink(at: incompatibleBin.appending(path: "python3"), withDestinationURL: URL(filePath: "/usr/bin/false"))
            let searchPath = [incompatibleBin.path, pythonBin.path].joined(separator: ":")
            let selectedPython = try LocalMail.findPython(in: searchPath).get()
            precondition(selectedPython.path == python.path)
            if case .success = LocalMail.findPython(in: incompatibleBin.path) {
                preconditionFailure("An incompatible Python must not be used by the relay.")
            }
            // Known global choices from the isolated home, including a provider with no local choice.
            try ModelChoices.shared.set("global-codex", for: .codex)
            try ModelChoices.shared.set("global-gemini", for: .gemini)
            try ModelChoices.shared.set("global-cursor", for: .cursor)

            inbox.rememberRoute(AddressedDraft(agent: .gemini), in: first)
            inbox.setModel("gemini-first", for: .gemini, in: first)
            inbox.rememberRoute(AddressedDraft(agent: .cursor), in: second)
            inbox.setModel("cursor-second", for: .cursor, in: second)
            inbox.setModel("temporary", for: .codex, in: second)
            inbox.setModel(nil, for: .codex, in: second)
            inbox.setModel("", for: .cursor, in: first) // Explicit provider default, distinct from inheritance.
            inbox.rememberRoute(AddressedDraft(agent: .codex), in: project)
            inbox.setModel("draft-codex", for: .codex, in: project)
            inbox.moveComposerSettings(from: project, to: created)
            precondition(defaults.synchronize())
            try await verifyDetection(in: home)
            let setup = Process()
            setup.executableURL = try LocalMail.python.get()
            setup.arguments = ["-IB", "-c", """
                import pathlib, sqlite3, sys
                sys.path.insert(0, sys.argv[1])
                import mail_store
                path = pathlib.Path(sys.argv[2])
                mail_store.initialize(path)
                db = sqlite3.connect(path)
                db.execute("INSERT INTO projects(human_key) VALUES('test-wal')")
                db.commit()
                db.close()
                with sqlite3.connect(path.parent / "runtime.sqlite3") as runtime:
                    runtime.executescript('''
                        CREATE TABLE turns(id TEXT, request_id INTEGER, status TEXT, receipt INTEGER);
                        CREATE TABLE chat_questions(turn_id TEXT, response TEXT);
                        INSERT INTO turns VALUES ('a',1,'blocked',0),('b',1,'blocked',0),
                            ('c',2,'blocked',0),('d',3,'completed',0),('e',4,'blocked',1);
                        INSERT INTO chat_questions VALUES ('a',NULL),('b',NULL),('c','OK'),('d',NULL),('e',NULL);
                    ''')
                """, LocalMail.scripts.path, LocalMail.mailbox.path]
            try setup.run()
            setup.waitUntilExit()
            precondition(setup.terminationStatus == 0)
            precondition(!files.fileExists(atPath: LocalMail.mailbox.path + "-shm"))
        }
        let snapshot = try await Mailbox().snapshot()
        precondition(snapshot.projects.contains { $0.directory == "test-wal" })
        precondition(snapshot.decisionsByRequest == [1: 2])
        verifyNotifications()
        var day = UsageDay(date: .now)
        precondition(!day.hasMeasurements)
        day.counts[.codex] = TokenCount(attempts: 1)
        precondition(!day.hasMeasurements)
        day.counts[.codex] = TokenCount(measured: 1, attempts: 1)
        precondition(day.hasMeasurements)
        verifyDiscussions(in: inbox)
        try await verifyDeliveryRetry()
        verifyExchangeProgress()
        verifyMessageProgress()
        try verifyMessageAddressing()
        precondition(inbox.problem == nil)
        print(arguments[1] + " — verified conversations, inheritance, recipients and handoff")
        if arguments[1] == "restart" { defaults.removePersistentDomain(forName: arguments[3]) }
    }

    @MainActor private static func verifyNotifications() {
        let suite = "org.cue.tests.notifications." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let inbox = Inbox(defaults: defaults)
        let project = Project(id: 42, directory: "/tmp/Parcours")
        let messages = [1, 2].map {
            Message(id: $0, projectID: project.id, thread: "first", subject: "Relecture", body: "Contenu",
                    author: "Codex", date: Date(), parent: nil, readerConfirmed: false, mode: nil)
        }
        let snapshot = Snapshot(projects: [project], messages: messages)
        inbox.apply(Snapshot(projects: [project], messages: messages, decisionsByRequest: [1: 2, 2: 1]))
        precondition(inbox.conversations.first?.pendingDecisions == 3)
        inbox.apply(snapshot)
        precondition(inbox.conversations.first?.pendingDecisions == 0)
        inbox.rename(first, to: "Résultats")
        let match = inbox.referenceMatches("Résultats", excluding: second).first!
        precondition(match.suggestedScope(for: second) == .conversation)
        precondition(match.suggestedScope(for: .project(43)) == .link)
        precondition(match.suggestedScope(for: .recent("recent")) == .link)
        precondition(match.conversationText == "Codex — Contenu\n\nCodex — Contenu")
        precondition(match.canFollow(from: second) && !match.canFollow(from: first))
        precondition(!match.canFollow(from: .recent("recent")) && !match.canFollow(from: .project(43)))
        precondition(match.liveExcerpt == match.conversationText)
        let existing = DiscussionReference(location: second, title: match.title, scope: .link, text: "")
        let labeled = match.labeled(for: [existing])
        precondition(labeled.title == "Résultats (2)" && labeled.id == first)
        precondition(labeled.conversationText == match.conversationText && inbox.title(for: match.chat) == "Résultats")
        let attached = DiscussionReference(location: first, title: labeled.title, scope: .link, text: "")
        precondition(match.labeled(for: [attached]).title == labeled.title)
        let occupied = DiscussionReference(location: created, title: labeled.title, scope: .link, text: "")
        precondition(match.labeled(for: [existing, occupied]).title == "Résultats (3)")
        let long = Conversation(id: first, messages: Array(repeating: messages[0], count: 5000), lastActivity: .now)
        let largeMatch = ReferenceMatch(chat: long, title: "", projectName: "", query: "", message: messages[0])
        precondition(largeMatch.suggestedScope(for: second) == .passage)
        precondition(largeMatch.liveExcerpt == match.conversationText)
        let unicode = Message(id: 3, projectID: project.id, thread: "first", subject: "", body: String(repeating: "👩🏽‍💻", count: 300),
                              author: "Codex", date: Date(), parent: nil, readerConfirmed: false, mode: nil)
        let excerpt = ReferenceMatch(chat: Conversation(id: first, messages: [unicode, unicode], lastActivity: .now),
                                     title: "", projectName: "", query: "", message: unicode).liveExcerpt
        precondition(excerpt.utf8.count <= 1024 && excerpt.hasSuffix("👩🏽‍💻…"))
        let context = NotificationContext(project: 42, directory: project.directory, thread: "first", turn: "decision")
        let request = NotificationContext.request(message: 1, agent: "Codex", subject: "Relecture", context: context, inbox: inbox)
        precondition(request.identifier == "cue-question-decision")
        let expectedTitle = String(localized: "\(Agent.codex.rawValue) is waiting for your choice")
        precondition(request.content.title == expectedTitle && request.content.body == "Parcours · Résultats")
        let passage = NotificationPassage(message: 1, turn: "decision")
        inbox.selected = .project(project.id)
        inbox.reveal(passage)
        precondition(inbox.selected == first && inbox.notificationDestination?.passage == passage)
        inbox.notificationDestination = nil
        func open() {
            inbox.pendingNotification = (passage, request.content.threadIdentifier)
            inbox.apply(snapshot)
        }
        open()
        precondition(inbox.selected == first && inbox.notificationDestination?.passage == passage)
        _ = inbox.changeVisibility(of: [first], to: .archived)
        open()
        precondition(inbox.isArchived(first) && inbox.selected != first && inbox.archivedNotification?.passage == passage)
        precondition(inbox.archivedConversations(matching: " resultats ").first?.id == first)
        precondition(inbox.archivedConversations(matching: "Parcours").first?.id == first)
        precondition(inbox.archivedConversations(matching: "Autre").isEmpty)
        _ = inbox.changeVisibility(of: [first], to: .removed)
        open()
        precondition(inbox.archivedNotification == nil && inbox.notificationDestination == nil && inbox.notificationError != nil)
        precondition(inbox.archivedConversations(matching: "").isEmpty)
        let message = NotificationContext.request(message: 2, agent: "Codex", subject: "Re: Sujet", context: nil, inbox: inbox)
        precondition(message.identifier == "cue-message-2" && message.content.body == "Sujet")
    }

    private static func verifyDeliveryRetry() async throws {
        let mode = ChatMode(topicMode: "consult-claude")!
        func message(_ id: Int, author: String, parent: Int? = nil) -> Message {
            Message(id: id, projectID: 1, thread: "fil", subject: "", body: "", author: author,
                    date: .now, parent: parent, readerConfirmed: false, mode: mode)
        }
        let request = message(107, author: "Vous")
        precondition(request.fromUser && message(108, author: "You").displayAuthor == request.displayAuthor)
        let question = message(118, author: "Claude Code", parent: 107)
        let answer = message(138, author: "Codex", parent: 118)
        let job: [String: Any] = ["target": 107, "retry_after": 1_796_214_550.0, "error_phase": "publication",
                                  "error_agent": "Codex", "error_parent": 118, "error_operation": "reply"]
        let project = Project(id: 1, directory: "/project")
        let file = LocalMail.relay.appending(path: "project-1.chat.waiting-107.json")
        try JSONSerialization.data(withJSONObject: job).write(to: file, options: .atomic)
        let reports = try await PendingDelivery.load(project: project, requests: [request], replies: [107: [question]])
        let retry = reports[request.id]?.retry
        precondition(retry?.agent == .codex && retry?.retryAt.timeIntervalSince1970 == 1_796_214_550.0)
        if let retry {
            let today = Calendar.current.isDateInToday(retry.retryAt)
            let time = retry.retryAt.formatted(date: today ? .omitted : .abbreviated, time: .shortened)
            precondition(retry.caption.contains(time) && retry.caption.contains(retry.title))
        }
        precondition(DeliveryRetry(job: job, request: request, replies: [question, answer]) == nil)
        try files.removeItem(at: file)
        var generationError = job
        generationError["error_phase"] = "generation"
        precondition(DeliveryRetry(job: generationError, request: request, replies: [question]) == nil)
        generationError["error"] = "Connexion requise"
        let interrupted = DeliveryRetry(job: generationError, request: request, replies: [question])
        precondition(interrupted?.isPublication == false && interrupted?.detail == "Connexion requise")
    }

    @MainActor private static func verifyExchangeProgress() {
        let mode = ChatMode(rawValue: "consult-21")!
        func message(_ id: Int, _ author: String, _ parent: Int? = nil) -> Message {
            Message(id: id, projectID: 1, thread: "fil", subject: "", body: "", author: author,
                    date: Date(timeIntervalSince1970: Double(id)), parent: parent, readerConfirmed: false, mode: mode)
        }
        let root = message(1, "You")
        let analysis = message(2, "Codex", 1)
        let feedback = message(3, "Claude Code", 2)
        let final = message(4, "Codex", 3)
        let chain = [root, analysis, feedback, final]
        precondition(TranscriptDelivery(chain).continuations.isEmpty)
        let followUp = message(5, "Codex", 1)
        precondition(TranscriptDelivery([root, analysis, followUp]).continuations == [5])
        precondition(TranscriptDelivery([root, analysis, message(65, "Codex", 1)]).continuations.isEmpty)
        for count in 0...3 {
            let delivery = TranscriptDelivery(Array(chain.prefix(count + 1)))
            if count == 3 { precondition(delivery.summaries.isEmpty) }
            else { precondition(delivery.summaries[count + 1] == root) }
            let summary = InlineActivitySummary(activities: [], mode: mode, prerequisites: [:], replies: delivery.replies[1] ?? [])
            let progress = summary.agentProgress
            precondition(progress.map(\.agent) == [.codex, .claude])
            if count < 3 {
                precondition(summary.caption(progress).hasPrefix("\(count + 1)/3"))
            } else {
                precondition(progress.allSatisfy { $0.state == .published })
            }
        }
        var question = message(5, "Codex")
        question.peerRecipient = .claude
        question.delegationOrigin = root.id
        var reply = message(6, "Claude Code", 5)
        reply.peerRecipient = .codex
        let delivery = TranscriptDelivery([root, question, reply])
        precondition(delivery.replies[root.id] == nil && delivery.exchanges[root.id] == [question, reply])
        precondition(delivery.summaries[reply.id] == root)
        let newer = message(7, "You")
        let delayed = message(8, "Codex", 3)
        let interleaved = TranscriptDelivery([root, analysis, feedback, newer, delayed])
        precondition(interleaved.pending == [newer])
        precondition(interleaved.delayedReplies[8] == root)
        question.delegationOrigin = nil
        question.peerFailure = "Unavailable"
        let conversation = Conversation(id: first, messages: [question], lastActivity: .now)
        precondition(!conversation.pending)
    }

    @MainActor private static func verifyMessageProgress() {
        let mode = ChatMode(recipients: [.codex, .gemini, .cursor])!
        var request = Message(id: 20, projectID: 1, thread: "fil", subject: "", body: "@Gemini @Codex @Cursor",
                              author: "You", date: .now, parent: nil, readerConfirmed: false, mode: mode)
        precondition(request.progressOrder == [.gemini, .codex, .cursor])
        request.deliveryOrder = [.cursor, .gemini, .codex]
        let summary = InlineActivitySummary(activities: [], mode: mode, prerequisites: [:], replies: [],
                                            deliveryOrder: request.progressOrder)
        precondition(summary.agentProgress.map(\.agent) == request.deliveryOrder)
        let queued = PendingDelivery(job: ["queued": true], request: request, replies: [])
        let waiting = InlineActivitySummary(activities: [], mode: mode, prerequisites: [:], replies: [], delivery: queued)
        precondition(waiting.caption(waiting.agentProgress) == String(localized: "Queued"))
        precondition(!queued.readOnly && queued.retry == nil)
        let projectWait = PendingDelivery(job: ["queued": true, "waiting_for_project": true], request: request, replies: [])
        let editing = InlineActivitySummary(activities: [], mode: mode, prerequisites: [:], replies: [], delivery: projectWait)
        precondition(editing.caption(editing.agentProgress) == String(localized: "Waiting for another conversation to finish editing this project"))
        let reading = PendingDelivery(job: ["read_only": true], request: request, replies: [])
        precondition(reading.readOnly && !reading.queued)

        func responses(to parent: Message) -> [Message] {
            request.deliveryOrder.enumerated().map { index, agent in
                Message(id: parent.id + 1 + index, projectID: 1, thread: "fil", subject: "", body: "OK",
                        author: agent.rawValue, date: .now, parent: parent.id, readerConfirmed: false, mode: mode)
            }
        }
        let replies = responses(to: request)
        let partial = TranscriptDelivery([request] + replies.dropLast())
        precondition(partial.summaries[22] == request)
        let complete = TranscriptDelivery([request] + replies)
        precondition(complete.summaries.isEmpty && complete.pending.isEmpty)

        let newer = Message(id: 24, projectID: 1, thread: "fil", subject: "", body: "Next", author: "You",
                            date: .now, parent: nil, readerConfirmed: false, mode: mode)
        let interleaved = [request] + replies.dropLast() + [newer] + responses(to: newer)
        let conversation = Conversation(id: request.location, messages: interleaved, lastActivity: .now)
        precondition(conversation.pendingRequest { _ in true } == request.id)
        precondition(conversation.pendingRequest { $0.id == newer.id } == nil)
        precondition(!Conversation(id: request.location, messages: [request] + replies, lastActivity: .now).pending)
    }

    @MainActor private static func verifyDiscussions(in inbox: Inbox) {
        let snippet = "if ready {\n    send()\n}"
        precondition(TranscriptBlock.parse("```swift\n\(snippet)\n```") == [.code(language: "swift", text: snippet, closed: true)])
        let prose = "Le point #4.\n\nSuite de la réponse."
        let table = "| A | B |\n| --- | --- |\n| 1 | 2 |"
        let image = "![Schéma](diagram.svg)"
        let answer = "## Résultat\n\(prose)\n\n\(table)\n\n### Exemple\n\(image)\nConclusion"
        precondition(MarkdownParagraph.readingBlocks(answer) == ["## Résultat", prose, table, "### Exemple", image, "Conclusion"])

        var draft = AddressedDraft(text: "@Cursor @Gemini Relis `@Claude` et contacte test@exemple.fr", agent: .claude)
        draft.mentionModels = [.cursor: "model-c", .gemini: "model-g"]
        precondition(draft.recipients == [.gemini, .cursor])
        precondition(draft.models(over: ["Cursor Agent": "global"])["Cursor Agent"] == "model-c")
        precondition(ChatMode(rawValue: draft.route.rawValue)?.recipients == draft.recipients)
        draft.editText(draft.text.replacingOccurrences(of: "@Gemini", with: ""))
        precondition(draft.mentionModels == [.cursor: "model-c"])
        precondition(draft.nextDraft.mentionModels == nil)
        precondition(draft.route == ChatMode(addressing: .cursor))
        draft.text += " @Codex."
        precondition(draft.recipients == [.codex, .cursor])
        draft.mentionModels = nil
        draft.text = "@ensemble relecture"
        precondition(draft.obsoleteEnsemble && !draft.route.isConsultation)
        precondition(ChatMode(rawValue: "group-cursor+unknown") == nil)
        precondition(ChatMode(topicMode: "group-12") == ChatMode(recipients: [.claude, .codex]))
        precondition(ChatMode(topicMode: "group-1234")?.recipients == [.claude, .codex, .gemini, .cursor])
        precondition(ChatMode(topicMode: "group-11") == nil)
        precondition(ChatMode(topicMode: "group-21") == nil)
        precondition(ChatMode(topicMode: "group-1?") == nil)
        for agent in Agent.allCases {
            precondition(ComposerToken.addressees(in: "@\(agent.mention) Hello") == [agent])
            precondition(Agent(displayName: agent.mention) == agent)
            precondition(ChatMode(rawValue: "address-" + agent.address)?.recipients == [agent])
        }
        precondition(ChatMode(rawValue: "address-gemini")?.receiptReader == nil)
        precondition(ChatMode(rawValue: "address-codex")?.receiptReader == .claude)
        let allCodes = String(Agent.allCases.map(\.topicCode))
        precondition(ChatMode(topicMode: "group-" + allCodes)?.recipients == Agent.allCases)
        let firstDraft = inbox.composerDraft(for: first, lastAgent: .claude)
        let secondDraft = inbox.composerDraft(for: second, lastAgent: .claude)
        precondition(firstDraft.agent == .gemini && firstDraft.route == ChatMode(addressing: .gemini) && firstDraft.recipients == [.gemini])
        precondition(secondDraft.agent == .cursor && secondDraft.route == ChatMode(addressing: .cursor) && secondDraft.recipients == [.cursor])
        precondition(inbox.models(for: first)[Agent.gemini.rawValue] == "gemini-first")
        precondition(inbox.models(for: second)[Agent.gemini.rawValue] == "global-gemini")
        precondition(inbox.models(for: second)[Agent.cursor.rawValue] == "cursor-second")
        precondition(inbox.models(for: first)[Agent.cursor.rawValue] == "")
        precondition(inbox.modelOverride(for: .cursor, in: first) == "")
        precondition(inbox.modelOverride(for: .gemini, in: second) == nil)
        precondition(inbox.models(for: second)[Agent.codex.rawValue] == "global-codex")
        let moved = inbox.composerDraft(for: created, lastAgent: nil)
        precondition(moved.agent == .codex && moved.route.primary == .codex && moved.recipients == [.codex])
        precondition(inbox.models(for: created)[Agent.codex.rawValue] == "draft-codex")
        precondition(inbox.models(for: project)[Agent.codex.rawValue] == "global-codex")
        let cleared = inbox.composerDraft(for: project, lastAgent: .cursor)
        precondition(cleared.recipients == [.cursor])
        for agent in Agent.allCases {
            let mode = AddressedDraft(text: "@\(agent.mention) Vérifie ce point.").route
            precondition(mode.primary == agent && mode.replies == 1)
        }
    }

    @MainActor private static func verifyMessageAddressing() throws {
        let task = AddressedDraft(text: "@Codex Vérifie la compilation", agent: .claude)
        precondition(task.route.primary == .codex && task.nextDraft.agent == .codex)
        var fallback = AddressedDraft(text: "Demande à @Claude son avis.", agent: .claude)
        fallback.replaceRecipient(.claude, with: .gemini)
        precondition(fallback.recipients == [.gemini] && fallback.text == "Demande à @Claude son avis.")
        var group = AddressedDraft(
            text: "«Bilan 🧪 @Claude» @Claude: @Codex et @claude. Consulte @Claude. `@Claude`",
            agent: .cursor, references: [.init(location: .thread(1, "B"), title: "Bilan 🧪 @Claude", scope: .link, text: "")],
            mentionModels: [.claude: "old", .codex: "keep"])
        precondition(group.addressOffsets.count == 3)
        group.replaceRecipient(.claude, with: .gemini)
        precondition(group.text == "«Bilan 🧪 @Claude» @Gemini: @Codex et @Gemini. Consulte @Claude. `@Claude`")
        precondition(Set(group.recipients) == [.gemini, .codex] && group.nextDraft.agent == .cursor)
        precondition(group.mentionModels == [.codex: "keep"] && group.nextDraft.mentionModels == nil)
        group.replaceRecipient(.gemini, with: nil)
        precondition(group.recipients == [.codex] && group.mentionModels == [.codex: "keep"])
        precondition(group.text.contains("«Bilan 🧪 @Claude»") && group.text.contains("Consulte @Claude"))
        group.replaceRecipient(.codex, with: nil)
        precondition(group.recipients == [.codex])
        var single = AddressedDraft(text: "@Claude vérifie ceci", agent: .codex, mentionModels: [.claude: "old"])
        single.replaceRecipient(.claude, with: .cursor)
        precondition(single.text == "@Cursor vérifie ceci" && single.agent == .codex)
        precondition(single.nextDraft.agent == .cursor && single.mentionModels == nil)
        // Old drafts must not silently assign a task or schedule a second opinion.
        let saved = Data(#"{"text":"@Gemini Ton avis ?","agent":"Codex","extensions":[],"assignTask":true,"secondOpinion":"Claude Code"}"#.utf8)
        let restoredDraft = try JSONDecoder().decode(AddressedDraft.self, from: saved)
        precondition(restoredDraft.route.turns == [.gemini])
        let encoded = try JSONEncoder().encode(restoredDraft)
        let fields = try JSONSerialization.jsonObject(with: encoded) as! [String: Any]
        precondition(fields["assignTask"] == nil && fields["secondOpinion"] == nil)

        // Existing exchanges still need their original sequence for display and retries.
        for lead in Agent.allCases {
            for peer in Agent.allCases where lead != peer {
                let mode = ChatMode(topicMode: "consult-\(lead.topicCode)\(peer.topicCode)")
                precondition(mode?.turns == [lead, peer, lead])
            }
        }
        precondition(ChatMode(rawValue: "consult-11") == nil)
        precondition(ChatMode(rawValue: "consult-123") == nil)
        precondition(AddressedDraft(text: "@Codex A @Claude B").route.isGroup)
        var draft = AddressedDraft(text: "@Codex confie à @Claude la vérification du lot B.", agent: .claude)
        precondition(draft.recipients == [.codex])
        precondition(draft.addressOffsets == [0])
        precondition(draft.messageBody.contains("@Claude"))
        draft.mentionModels = [.codex: "selected-codex"]
        precondition(draft.models(over: [:])["Codex"] == "selected-codex")
        draft.agent = .codex
        draft.text = "Demande à @Claude son avis."
        precondition(draft.recipients == [.codex])
        precondition(draft.addressOffsets.isEmpty)
        draft.text = "@Claude, demande un avis à @Codex."
        precondition(draft.recipients == [.claude])
        draft.text = "@Claude vérifie le lot A. @Codex vérifie le lot B."
        precondition(draft.route.isGroup)
        draft.text = "@Claude et @Codex vérifiez le total."
        precondition(draft.route.isGroup)
        draft.text = "@Claude vérifie le lot B."
        precondition(draft.recipients == [.claude])
        draft.text = "@Codex explique la commande `demande à @Claude`."
        precondition(draft.recipients == [.codex])
        for text in ["la discussion «Parcours»", "the conversation “Parcours”", "a discussion Parcours"] {
            precondition(ComposerToken.reference(in: text, at: text.endIndex)?.name == "Parcours")
        }
        let old = Data(#"{"text":"Analyse.","agent":"Codex","extensions":[],"consultationLead":"Codex","consult":true}"#.utf8)
        let skill = try JSONDecoder().decode(MailExtension.self, from: Data(
            #"{"id":"jade","name":"controle-jade","kind":"skill","scope":"project","invocation":"$controle-jade","description":"","pluginID":"","enabled":true}"#.utf8))
        var skillDraft = AddressedDraft(text: "Vérifie", agent: .codex)
        skillDraft.attach(skill, to: .codex)
        precondition(skillDraft.messageBody == "Vérifie /controle-jade ")
        skillDraft.editText("Vérifie /controle-jade.")
        precondition(skillDraft.extensions[.codex] == skill)
        skillDraft.editText("Vérifie le chemin /tmp/controle-jade")
        precondition(skillDraft.extensions.isEmpty)
        let restored = try JSONDecoder().decode(AddressedDraft.self, from: old)
        precondition(restored.recipients == [.codex])
        precondition(ChatMode(topicMode: "consult-codex")?.turns == [.codex, .claude, .codex])
    }

    @MainActor private static func verifyDetection(in home: URL) async throws {
        let bin = home.appending(path: "bin")
        try files.createDirectory(at: bin, withIntermediateDirectories: false)
        let choices = ModelChoices.shared
        await choices.refreshIfNeeded(searchPath: bin.path)
        precondition(choices.installed.isEmpty)
        let fixture = bin.appending(path: "cursor-agent")
        try "#!/bin/sh\n[ \"$1\" = --list-models ] || exit 3\necho 'fixture-model - Fixture model'\n"
            .write(to: fixture, atomically: true, encoding: .utf8)
        try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: fixture.path)
        await choices.refreshIfNeeded(searchPath: bin.path)
        precondition(choices.installed == [.cursor])
        precondition(choices.options[.cursor]?.contains { $0.id == "fixture-model" } == true)
        // A sign-in or CLI update may change the models at the same executable path.
        try "#!/bin/sh\necho 'new-model - New model'\n".write(to: fixture, atomically: false, encoding: .utf8)
        await choices.refreshIfNeeded(searchPath: bin.path, force: true)
        precondition(choices.options[.cursor]?.map(\.id) == ["", "new-model"])
        try files.removeItem(at: fixture)
        await choices.refreshIfNeeded(searchPath: bin.path)
        precondition(choices.installed.isEmpty && choices.options[.cursor] == nil)
        let openCode = bin.appending(path: "opencode")
        try "#!/bin/sh\necho 'opencode/deepseek-chat'\necho 'example/other'\n"
            .write(to: openCode, atomically: true, encoding: .utf8)
        try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: openCode.path)
        await choices.refreshIfNeeded(searchPath: bin.path)
        precondition(choices.installed == [.deepseek, .opencode])
        precondition(choices.options[.deepseek]?.map(\.id) == ["", "opencode/deepseek-chat"])
        precondition(choices.issues[.grok] != nil)
        try files.removeItem(at: openCode)
        await choices.refreshIfNeeded(searchPath: bin.path)
        precondition(choices.installed.isEmpty)
        print("Agent detection passed before installation, after installation with a model, and after removal.")
    }
}
