import SwiftUI
import IOKit.pwr_mgt

struct CaffeineDiscussion: Sendable {
    let location: Location
    let directory: String
    let projectID: Int
    let thread: String
    let messageIDs: Set<Int>
    let queuedRequest: Int?

    /// The relay advances its chat cursor when a request finishes or pauses for an answer.
    nonisolated static func working(in discussions: [Self], relay: URL, relayRunning: Bool) throws -> Set<Location> {
        guard !discussions.isEmpty else { return [] }
        var active = Set<Location>()
        struct Lane: Decodable { let cursor: Int; let error: String? }
        let file = relay.appending(path: "runtime.sqlite3")
        let db = FileManager.default.fileExists(atPath: file.path) ? try ActivityDatabase(file: file) : nil
        var tables = Set<String>()
        try db?.read("SELECT name FROM sqlite_master WHERE type='table'") {
            if let name = $0.string(0) { tables.insert(name) }
        }
        for chat in discussions {
            if relayRunning, let request = chat.queuedRequest {
                let url = relay.appending(path: "project-\(chat.projectID).chat.json")
                if let data = try? Data(contentsOf: url), let lane = try? JSONDecoder().decode(Lane.self, from: data),
                   lane.error == nil, request > lane.cursor {
                    active.insert(chat.location)
                }
            }
            guard !active.contains(chat.location), let db else { continue }
            let scope = [chat.directory, chat.thread]
            if relayRunning && tables.contains("parallel_steps") {
                try db.read("""
                    SELECT 1 FROM parallel_steps WHERE project=? AND thread=? AND status IN ('queued','running') LIMIT 1
                    """, scope) { _ in active.insert(chat.location) }
            }
            func observeOwner(_ row: ActivityRow) {
                guard let pid = row.number(0).flatMap(Int32.init(exactly:)), pid > 0 else { return }
                if kill(pid, 0) == 0 || errno == EPERM { active.insert(chat.location) }
            }
            if tables.contains("cue_plan_updates") {
                try db.read("SELECT owner FROM cue_plan_updates WHERE project=? AND thread=? AND revision IS NULL AND error IS NULL",
                            scope, row: observeOwner)
            }
            if tables.contains("cue_opinions") {
                try db.read("SELECT owner FROM cue_opinions WHERE project=? AND thread=? AND status='running'",
                            scope, row: observeOwner)
            }
            if tables.contains("turns") {
                try db.read("SELECT owner_pid,request_id FROM turns WHERE project=? AND status='running' AND request_id IS NOT NULL",
                            [chat.directory]) { row in
                    if let id = row.number(1), chat.messageIDs.contains(id) { observeOwner(row) }
                }
            }
        }
        return active
    }
}

extension EnvironmentValues {
    @Entry var caffeineLocation: Location?
}

@MainActor @Observable final class CaffeineMode {
    private static let preference = "keepDisplayAwake"
    private var assertion: IOPMAssertionID?
    private var global = false
    private var activeDiscussions = Set<Location>()
    private var corrections: [Process: Location] = [:]
    private(set) var error: String?

    var isEnabled: Bool {
        get { global }
        set {
            guard newValue != global, reconcile(required: newValue || !activeDiscussions.isEmpty) else { return }
            global = newValue
            UserDefaults.standard.set(newValue, forKey: Self.preference)
        }
    }

    func trackCorrection(_ process: Process, in location: Location) {
        corrections[process] = location
    }

    func update(working: Set<Location>, enabled: Set<Location>) {
        corrections = corrections.filter { $0.key.isRunning }
        activeDiscussions = working.union(corrections.values).intersection(enabled)
        _ = reconcile(required: global || !activeDiscussions.isEmpty)
    }

    func restore() {
        if UserDefaults.standard.bool(forKey: Self.preference) { isEnabled = true }
    }

    func stop() { _ = reconcile(required: false) }

    private func reconcile(required: Bool) -> Bool {
        if required, assertion == nil {
            var id: IOPMAssertionID = 0
            let result = IOPMAssertionCreateWithName(kIOPMAssertionTypePreventUserIdleDisplaySleep as CFString,
                IOPMAssertionLevel(kIOPMAssertionLevelOn), String(localized: "Cue · Caffeine Mode") as CFString, &id)
            guard result == kIOReturnSuccess else {
                error = String(localized: "macOS couldn’t keep the display awake.")
                return false
            }
            assertion = id
        } else if !required, let assertion {
            guard IOPMAssertionRelease(assertion) == kIOReturnSuccess else {
                error = String(localized: "macOS couldn’t restore automatic sleep.")
                return false
            }
            self.assertion = nil
        }
        error = nil
        return true
    }
}
