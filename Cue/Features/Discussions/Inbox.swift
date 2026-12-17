import Foundation

private struct ConversationPreferences: Codable {
    var title: String?
    var archived = false
    var removed = false
    var manuallyUnread = false
    var readThrough: Int?
    var caffeineDuringWork: Bool?
    var composerAgent: Agent?
    var modelOverrides: [String: String]?
}

enum DiscussionVisibility {
    case active, archived, removed
}

struct DiscussionChange: Identifiable {
    let id = UUID()
    let destination: DiscussionVisibility
    let original: [Location: DiscussionVisibility]
    fileprivate let emptyRecents: [String: Date]
    fileprivate let priorSelection: Location?
}

struct NotificationPassage: Hashable {
    let message: Int
    var turn: String?
}

struct NotificationDestination: Identifiable, Equatable {
    let id = UUID()
    let location: Location
    let passage: NotificationPassage
}

@MainActor @Observable final class Inbox {
    let mailbox = Mailbox()
    var projects: [Project] = []
    var conversations: [Conversation] = []
    var selected: Location?
    var pendingNotification: (passage: NotificationPassage, thread: String)?
    var notificationDestination: NotificationDestination?
    var archivedNotification: NotificationDestination?
    var notificationError: String?
    var visibleConversation: Location?
    @ObservationIgnored var visiblePassages = Set<NotificationPassage>()
    var problem: String?
    private let defaults: UserDefaults
    private static let conversationKey = "mail.conversationPreferences"
    private static let baselineKey = "mail.initialReadThrough"
    private static let hiddenProjectsKey = "mail.hiddenProjectIDs"
    private var hiddenProjects: Set<Int>
    private var preferences: [String: ConversationPreferences]
    private var initialReadThrough: Int?
    private var latestIncoming: [Location: Int] = [:]
    private var previous: Snapshot?
    private var unfinishedRecent: [String: Date]
    private var registeredRecentWorkspace: Project?
    var recentWorkspace: Project { registeredRecentWorkspace ?? Project(id: 0, directory: LocalMail.recentDirectory.path) }
    var project: Project? { project(for: selected) }
    func project(for location: Location?) -> Project? {
        guard let location else { return nil }
        if case .recent = location { return recentWorkspace }
        return projects.first { $0.id == location.projectID }
    }
    func parent(of location: Location) -> Location? {
        location.projectID.map(Location.project)
    }

    func recentDiscussion(preferring selection: Location?, canReuse: (Location) -> Bool) throws -> Location {
        try FileManager.default.createDirectory(at: LocalMail.recentDirectory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        func isAvailable(_ location: Location) -> Bool {
            !isArchived(location) && !isRemoved(location) && canReuse(location)
        }
        if let selection, case .recent(let key) = selection, unfinishedRecent[key] != nil, isAvailable(selection) {
            return selection
        }
        if let existing = unfinishedRecent.filter({ isAvailable(.recent($0.key)) }).max(by: { $0.value < $1.value }) {
            return .recent(existing.key)
        }
        let key = UUID().uuidString
        let location = Location.recent(key)
        let now = Date()
        unfinishedRecent[key] = now
        defaults.set(unfinishedRecent, forKey: "mail.unfinishedRecent")
        conversations.insert(Conversation(id: location, messages: [], lastActivity: now), at: 0)
        latestIncoming[location] = 0
        return location
    }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        unfinishedRecent = defaults.dictionary(forKey: "mail.unfinishedRecent") as? [String: Date] ?? [:]
        hiddenProjects = Set(defaults.array(forKey: Self.hiddenProjectsKey) as? [Int] ?? [])
        initialReadThrough = defaults.object(forKey: Self.baselineKey) as? Int
        preferences = [:]
        if let data = defaults.data(forKey: Self.conversationKey) {
            do { preferences = try PropertyListDecoder().decode([String: ConversationPreferences].self, from: data) }
            catch { problem = String(localized: "Unable to read local conversation preferences.") }
        }
    }

    func title(for conversation: Conversation) -> String {
        preferences[conversation.id.pinKey]?.title ?? conversation.messages.first?.subject ?? String(localized: "New Conversation")
    }

    func notificationTitle(for location: Location, fallback: String) -> String {
        preferences[location.pinKey]?.title ?? fallback
    }

    func archivedConversations(matching search: String) -> [Conversation] {
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        return conversations.filter { chat in
            guard isArchived(chat.id) else { return false }
            return query.isEmpty || title(for: chat).localizedStandardContains(query)
                || project(for: chat.id)?.name.localizedStandardContains(query) == true
        }
    }

    func sidebarTitle(for conversation: Conversation) -> String {
        if let renamed = preferences[conversation.id.pinKey]?.title { return renamed }
        guard let message = conversation.messages.first else { return String(localized: "New Conversation") }
        let subject = message.subject
        // The relay appends an ellipsis to generated subjects cut at 72 characters.
        if message.fromUser, subject.hasSuffix("…"), message.body != subject,
           message.body.split(whereSeparator: \.isWhitespace).joined(separator: " ").prefix(73).count > 72 {
            return String(subject.dropLast())
        }
        return subject
    }

    func composerDraft(for id: Location, lastAgent: Agent?) -> AddressedDraft {
        let saved = preferences[id.pinKey]
        let installed = ModelChoices.shared.installed
        let preferred = saved?.composerAgent ?? lastAgent
        let agent = preferred ?? installed.first ?? .claude
        return AddressedDraft(agent: agent)
    }

    func models(for id: Location) -> [String: String] {
        ModelChoices.shared.values.merging(preferences[id.pinKey]?.modelOverrides ?? [:]) { _, local in local }
    }

    func modelOverride(for agent: Agent, in id: Location) -> String? {
        preferences[id.pinKey]?.modelOverrides?[agent.rawValue]
    }

    func setModel(_ model: String?, for agent: Agent, in id: Location) {
        var overrides = preferences[id.pinKey]?.modelOverrides ?? [:]
        overrides[agent.rawValue] = model
        preferences[id.pinKey, default: ConversationPreferences()].modelOverrides = overrides.isEmpty ? nil : overrides
        savePreferences()
    }

    func rememberRoute(_ draft: AddressedDraft, in id: Location) {
        preferences[id.pinKey, default: ConversationPreferences()].composerAgent = draft.agent
        savePreferences()
    }

    func moveComposerSettings(from source: Location, to thread: Location) {
        guard source != thread, var original = preferences[source.pinKey] else { return }
        var target = preferences[thread.pinKey] ?? ConversationPreferences()
        target.composerAgent = original.composerAgent
        target.modelOverrides = original.modelOverrides
        preferences[thread.pinKey] = target
        original.composerAgent = nil
        original.modelOverrides = nil
        preferences[source.pinKey] = original
        savePreferences()
    }

    func usesCaffeine(_ id: Location) -> Bool { preferences[id.pinKey]?.caffeineDuringWork == true }

    func setCaffeine(_ enabled: Bool, for id: Location) {
        update([id]) { $0.caffeineDuringWork = enabled ? true : nil }
    }

    var caffeineDiscussions: [CaffeineDiscussion] {
        conversations.compactMap { chat in
            guard usesCaffeine(chat.id), let project = project(for: chat.id) else { return nil }
            let key: String
            switch chat.id {
            case .thread(_, let thread), .recent(let thread): key = thread
            case .project: return nil
            }
            return CaffeineDiscussion(location: chat.id, directory: project.directory, projectID: project.id,
                thread: key, messageIDs: Set(chat.messages.map(\.id)),
                queuedRequest: chat.pendingRequest { $0.fromUser && $0.mode != nil })
        }
    }

    func isArchived(_ id: Location) -> Bool { preferences[id.pinKey]?.archived == true }
    func isRemoved(_ id: Location) -> Bool { preferences[id.pinKey]?.removed == true }

    func isUnread(_ id: Location) -> Bool {
        guard let latest = latestIncoming[id], !isRemoved(id) else { return false }
        let settings = preferences[id.pinKey]
        return settings?.manuallyUnread == true || latest > (settings?.readThrough ?? initialReadThrough ?? 0)
    }

    func markRead(_ id: Location) {
        guard isUnread(id), let latest = latestIncoming[id] else { return }
        update([id]) {
            $0.readThrough = max(latest, initialReadThrough ?? 0)
            $0.manuallyUnread = false
        }
    }

    func markUnread(_ id: Location) {
        update([id]) { $0.manuallyUnread = true }
    }

    func rename(_ id: Location, to title: String) {
        let name = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return }
        update([id]) { $0.title = name }
    }

    private func visibility(of id: Location) -> DiscussionVisibility {
        if isRemoved(id) { return .removed }
        return isArchived(id) ? .archived : .active
    }

    private func setVisibility(_ value: DiscussionVisibility, for id: Location) {
        preferences[id.pinKey, default: ConversationPreferences()].removed = value == .removed
        preferences[id.pinKey, default: ConversationPreferences()].archived = value == .archived
    }

    func changeVisibility(of ids: Set<Location>, to destination: DiscussionVisibility) -> DiscussionChange? {
        var original: [Location: DiscussionVisibility] = [:]
        var emptyRecents: [String: Date] = [:]
        for id in ids where latestIncoming[id] != nil && !isRemoved(id) {
            let current = visibility(of: id)
            guard current != destination else { continue }
            original[id] = current
            if destination == .removed, case .recent(let key) = id,
               let date = unfinishedRecent.removeValue(forKey: key) { emptyRecents[key] = date }
            setVisibility(destination, for: id)
        }
        guard !original.isEmpty else { return nil }
        let priorSelection = selected.flatMap { original[$0] == nil ? nil : $0 }
        if destination != .active, let priorSelection { selected = parent(of: priorSelection) }
        if destination == .removed { conversations.removeAll { original[$0.id] != nil } }
        if !emptyRecents.isEmpty { defaults.set(unfinishedRecent, forKey: "mail.unfinishedRecent") }
        savePreferences()
        return DiscussionChange(destination: destination, original: original, emptyRecents: emptyRecents, priorSelection: priorSelection)
    }

    func undo(_ change: DiscussionChange) {
        var restored = Set<Location>()
        for (id, value) in change.original where visibility(of: id) == change.destination {
            setVisibility(value, for: id)
            restored.insert(id)
        }
        guard !restored.isEmpty else { return }
        let selectionBeforeUndo = selected
        savePreferences()
        if change.destination == .removed {
            for (key, date) in change.emptyRecents where restored.contains(.recent(key)) { unfinishedRecent[key] = date }
            if !change.emptyRecents.isEmpty { defaults.set(unfinishedRecent, forKey: "mail.unfinishedRecent") }
            // Rebuild from the latest messages, including any replies received during the undo interval.
            let snapshot = previous ?? Snapshot(projects: projects, messages: [])
            previous = nil
            apply(snapshot)
            selected = selectionBeforeUndo
        }
        if let current = selected, restored.contains(current), isArchived(current) { selected = parent(of: current) }
        if let prior = change.priorSelection, restored.contains(prior),
           !isArchived(prior), selected == parent(of: prior), project(for: prior) != nil { selected = prior }
    }

    private func update(_ ids: Set<Location>, _ edit: (inout ConversationPreferences) -> Void) {
        for id in ids where latestIncoming[id] != nil && !isRemoved(id) {
            edit(&preferences[id.pinKey, default: ConversationPreferences()])
        }
        savePreferences()
    }

    private func savePreferences() {
        do { defaults.set(try PropertyListEncoder().encode(preferences), forKey: Self.conversationKey) }
        catch { problem = String(localized: "Unable to save local conversation preferences.") }
    }

    func hideProject(_ project: Project) {
        guard hiddenProjects.insert(project.id).inserted else { return }
        if selected?.projectID == project.id { selected = nil }
        applyProjectVisibility()
    }

    @discardableResult
    func restoreProject(at folder: URL) -> Project? {
        guard let project = previous?.projects.first(where: { $0.folderURL.path == folder.path }),
              hiddenProjects.remove(project.id) != nil else { return nil }
        applyProjectVisibility()
        return project
    }

    private func applyProjectVisibility() {
        defaults.set(Array(hiddenProjects), forKey: Self.hiddenProjectsKey)
        if let snapshot = previous {
            previous = nil
            apply(snapshot)
        }
    }

    private func location(for message: Message) -> Location {
        message.projectID == registeredRecentWorkspace?.id ? .recent(message.thread) : message.location
    }

    func apply(_ current: Snapshot) {
        if initialReadThrough == nil {
            let baseline = current.messages.last?.id ?? 0
            defaults.set(baseline, forKey: Self.baselineKey)
            initialReadThrough = baseline
        }
        if previous != current {
            registeredRecentWorkspace = current.projects.first(where: \.isRecentWorkspace)
            projects = current.projects.filter { !$0.isRecentWorkspace && !hiddenProjects.contains($0.id) }
            let grouped = Dictionary(grouping: current.messages.filter { !hiddenProjects.contains($0.projectID) }, by: location(for:))
            latestIncoming = grouped.mapValues { $0.last(where: { !$0.fromUser })?.id ?? 0 }
            conversations = grouped.compactMap {
                guard !isRemoved($0.key), let last = $0.value.last else { return nil }
                let count = current.decisionsByRequest.isEmpty ? 0 : $0.value.reduce(0) {
                    $0 + (current.decisionsByRequest[$1.id] ?? 0)
                }
                return Conversation(id: $0.key, messages: $0.value, lastActivity: last.date, pendingDecisions: count)
            }
            let saved = unfinishedRecent
            for (key, date) in saved {
                let id = Location.recent(key)
                if grouped[id] != nil || isRemoved(id) {
                    unfinishedRecent.removeValue(forKey: key)
                } else {
                    conversations.append(Conversation(id: id, messages: [], lastActivity: date))
                    latestIncoming[id] = 0
                }
            }
            if saved.count != unfinishedRecent.count { defaults.set(unfinishedRecent, forKey: "mail.unfinishedRecent") }
            conversations.sort { $0.lastActivity > $1.lastActivity }
            previous = current
            if selected == nil {
                selected = conversations.first { !isArchived($0.id) }?.id ?? projects.first.map { .project($0.id) }
            }
        }
        if let (passage, thread) = pendingNotification {
            pendingNotification = nil
            reveal(passage, thread: thread)
        }
    }

    func reveal(_ passage: NotificationPassage, thread: String = "") {
        archivedNotification = nil
        notificationDestination = nil
        notificationError = nil
        guard let message = previous?.messages.first(where: { $0.id == passage.message }) else {
            notificationError = String(localized: "The excerpt for this notification is unavailable.")
            return
        }
        let target = location(for: message)
        guard (thread.isEmpty || target.pinKey == thread), !hiddenProjects.contains(message.projectID), !isRemoved(target) else {
            notificationError = String(localized: "This conversation is unavailable in Cue.")
            return
        }
        let destination = NotificationDestination(location: target, passage: passage)
        if isArchived(target) {
            archivedNotification = destination
        } else {
            selected = target
            notificationDestination = destination
        }
    }

    func refresh() async {
        do {
            let current = try await mailbox.snapshot()
            apply(current)
            problem = await mailbox.relayError(projectID: project?.id)
        } catch { problem = error.localizedDescription }
    }
}
