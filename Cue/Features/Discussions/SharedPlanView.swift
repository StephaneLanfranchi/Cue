import SwiftUI

private struct PlanStep: Codable, Equatable {
    enum Status: String, Codable {
        case todo, doing, done
        var label: String {
            switch self { case .todo: String(localized: "To do"); case .doing: String(localized: "In progress"); case .done: String(localized: "Completed") }
        }
        var icon: String {
            switch self { case .todo: "circle"; case .doing: "clock"; case .done: "circle-check" }
        }
    }
    let title: String
    let status: Status
    let assignee: String?

    var description: String {
        [title, assignee].compactMap { $0 }.joined(separator: " · ")
    }
}

private struct ParallelStep: Identifiable, Equatable {
    let id: Int
    let request: Int
    let project, thread, agent, title, status: String

    var statusLabel: String {
        switch status {
        case "queued": String(localized: "Waiting")
        case "running": String(localized: "In progress")
        case "ready": String(localized: "Needs review")
        case "unchanged": String(localized: "No changes")
        case "completed": String(localized: "Completed")
        default: String(localized: "Interrupted")
        }
    }
}

private struct ParallelFile: Identifiable {
    var id: String { path }
    let path, diff: String
    let applied: Bool
}

private struct PlanState: Equatable {
    var parallel = [ParallelStep]()
    var revision = 0
    var steps = [PlanStep]()
    var author = ""
    var date: Date?
    var working: String?
    var error: String?

    nonisolated static func read(project: String, thread: String) throws -> Self {
        var state = Self()
        let url = LocalMail.relay.appending(path: "runtime.sqlite3")
        guard FileManager.default.fileExists(atPath: url.path) else { return state }
        let db = try ActivityDatabase(file: url)
        var exists = false
        try db.read("SELECT 1 FROM sqlite_master WHERE type='table' AND name='cue_plan_updates'") { _ in exists = true }
        guard exists else { return state }
        try db.read("""
            SELECT revision,steps,agent,updated,error,owner FROM cue_plan_updates
            WHERE project=? AND thread=? AND (revision IS NOT NULL OR rowid=(
                SELECT max(rowid) FROM cue_plan_updates WHERE project=? AND thread=?))
            ORDER BY rowid DESC LIMIT 2
            """, [project, thread, project, thread]) { row in
            if let revision = row.number(0), revision > state.revision, let text = row.string(1) {
                state.revision = revision
                state.steps = try JSONDecoder().decode([PlanStep].self, from: Data(text.utf8))
                state.author = row.string(2) ?? ""
                state.date = row.timestamp(3).map(Date.init(timeIntervalSince1970:))
            } else if row.number(0) == nil {
                if let error = row.string(4) { state.error = error }
                else if let pid = row.number(5).flatMap(Int32.init(exactly:)), kill(pid, 0) == -1, errno == ESRCH {
                    state.error = String(localized: "Update interrupted.")
                } else { state.working = row.string(2) }
            }
        }
        var hasParallel = false
        try db.read("SELECT 1 FROM sqlite_master WHERE type='table' AND name='parallel_steps'") { _ in hasParallel = true }
        if hasParallel {
            try db.read("""
                SELECT id,request,agent,title,status FROM parallel_steps WHERE project=? AND thread=?
                ORDER BY request DESC,id
                """, [project, thread]) { row in
                guard let id = row.number(0), let request = row.number(1), let agent = row.string(2),
                      let title = row.string(3), let status = row.string(4) else { return }
                state.parallel.append(.init(id: id, request: request, project: project, thread: thread,
                                            agent: agent, title: title, status: status))
            }
        }
        return state
    }
}

private struct PlanScope: Equatable {
    let project, thread: String
}

private extension EnvironmentValues {
    @Entry var discussionPlan: PlanState?
}

extension View {
    func observingDiscussionPlan(project: String?, thread: String?) -> some View {
        let scope = project.flatMap { directory in thread.map { PlanScope(project: directory, thread: $0) } }
        return modifier(DiscussionPlanObserver(scope: scope))
    }
}

private struct DiscussionPlanObserver: ViewModifier {
    let scope: PlanScope?
    @State private var displayedScope: PlanScope?
    @State private var snapshot: PlanState?

    func body(content: Content) -> some View {
        content
            .environment(\.discussionPlan, scope == displayedScope ? snapshot : nil)
            .task(id: scope) {
                guard let scope else { displayedScope = nil; snapshot = nil; return }
                while !Task.isCancelled {
                    let latest: PlanState
                    do {
                        latest = try await Task.detached(priority: .utility) {
                            try PlanState.read(project: scope.project, thread: scope.thread)
                        }.value
                    } catch {
                        guard !Task.isCancelled else { return }
                        var previous = displayedScope == scope ? snapshot ?? PlanState() : PlanState()
                        previous.error = String(localized: "Unable to read the plan.")
                        latest = previous
                    }
                    guard !Task.isCancelled else { return }
                    if displayedScope != scope || snapshot != latest {
                        displayedScope = scope
                        snapshot = latest
                    }
                    try? await Task.sleep(for: .milliseconds(500))
                }
            }
    }
}

struct DiscussionPlanFooter: View {
    @Environment(\.discussionPlan) private var plan
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var expanded = false
    @State private var showingParallel = false

    var body: some View {
        if let plan, !plan.steps.isEmpty || plan.working != nil {
            let steps = plan.steps
            let finished = steps.filter { $0.status == .done }.count
            let complete = !steps.isEmpty && finished == steps.count
            let next = steps.firstIndex { $0.status == .todo }
            let motion: Animation? = reduceMotion ? nil : .easeInOut(duration: 0.18)
            VStack(alignment: .leading, spacing: 4) {
                Button {
                    withAnimation(motion) { expanded.toggle() }
                } label: {
                    HStack(spacing: 7) {
                        TablerIcon(complete ? "circle-check" : "checklist", size: 15)
                            .foregroundStyle(complete ? ReviewColor.green : ReviewColor.muted)
                        Text(complete ? String(localized: "Plan complete") : String(localized: "Shared plan")).font(.callout.weight(.semibold))
                        Spacer(minLength: 4)
                        if !steps.isEmpty {
                            Text("\(finished)/\(steps.count)").font(.caption.monospacedDigit())
                                .contentTransition(.numericText(value: Double(finished)))
                        }
                        TablerIcon("chevron-down", size: 13).rotationEffect(.degrees(expanded ? 180 : 0))
                    }.padding(.horizontal, 4).frame(minHeight: 25).contentShape(Rectangle())
                }
                .buttonStyle(WorkspaceRowStyle())
                .accessibilityValue(String(localized: "\(finished) of \(steps.count) steps complete"))
                .cueTooltip(expanded ? String(localized: "Collapse Plan") : String(localized: "Show All Steps"))
                if expanded {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 4) {
                            ForEach(steps.indices, id: \.self) { i in
                                row(steps[i], next: i == next)
                            }
                        }
                    }.frame(maxHeight: 135).fixedSize(horizontal: false, vertical: true)
                        .scrollBounceBehavior(.basedOnSize)
                } else {
                    let running = steps.indices.filter { steps[$0].status == .doing }.prefix(plan.parallel.isEmpty ? 1 : 2)
                    let preview = [steps.lastIndex { $0.status == .done }].compactMap { $0 }
                        + Array(running) + [next].compactMap { $0 }
                    ForEach(preview, id: \.self) { i in row(steps[i], next: i == next) }
                }
                if let latest = plan.parallel.first {
                    let batch = plan.parallel.filter { $0.request == latest.request }
                    let statuses = Agent.allCases.compactMap { agent in
                        let jobs = batch.filter { $0.agent == agent.rawValue }
                        return jobs.first(where: { $0.status == "running" })
                            ?? jobs.first(where: { $0.status != "completed" }) ?? jobs.first
                    }
                    let heading = Label(String(localized: "Parallel work"), tabler: "git-branch", size: 14)
                    let agents = ForEach(statuses) { job in
                        AgentIdentityLabel(source: job.agent, title: job.agent + " · " + job.statusLabel, size: 12)
                            .foregroundStyle(ReviewColor.muted)
                    }
                    Button { showingParallel = true } label: {
                        HStack(spacing: 6) {
                            ViewThatFits(in: .horizontal) {
                                HStack(spacing: 6) {
                                    heading.fixedSize()
                                    Spacer(minLength: 4)
                                    agents.fixedSize()
                                }
                                VStack(alignment: .leading, spacing: 4) {
                                    heading
                                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 180), alignment: .leading)],
                                              alignment: .leading, spacing: 4) { agents }
                                        .padding(.leading, 20)
                                }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            TablerIcon("chevron-right", size: 12)
                        }.font(.caption).padding(.horizontal, 4).frame(minHeight: 24).contentShape(Rectangle())
                    }.buttonStyle(WorkspaceRowStyle())
                    .accessibilityValue(statuses.map { $0.agent + ", " + $0.statusLabel }.joined(separator: ". "))
                    .sheet(isPresented: $showingParallel) { ParallelResults() }
                }
                if let working = plan.working {
                    AgentIdentityLabel(source: working, title: String(localized: "\(working) is updating the plan…")).font(.caption).foregroundStyle(ReviewColor.muted)
                }
                if let error = plan.error {
                    Label(error, tabler: "alert-circle", size: 14).font(.callout).foregroundStyle(.red)
                }
            }
            .animation(motion, value: plan.revision)
            .padding(.horizontal, 12).padding(.vertical, 7)
            .foregroundStyle(ReviewColor.text)
            .background(ReviewColor.panel, in: RoundedRectangle(cornerRadius: 9))
            .padding(.horizontal, 16).frame(maxWidth: 712)
        }
    }

    private func row(_ step: PlanStep, next: Bool) -> some View {
        let label = next ? String(localized: "Up next") : step.status.label
        let color: Color = switch step.status {
        case .done: ReviewColor.green
        case .doing: ReviewColor.saffron
        case .todo: ReviewColor.muted
        }
        return HStack(alignment: .firstTextBaseline, spacing: 7) {
            // The text supplies the first line’s height and baseline, including at larger text sizes.
            Text("Ag").font(.callout).hidden()
                .frame(width: 16)
                .overlay {
                    TablerIcon(step.status.icon, size: 14)
                        .foregroundStyle(color).id(step.status)
                        .transition(.scale(scale: 0.75).combined(with: .opacity))
                }
                .accessibilityHidden(true)
            ZStack(alignment: .leading) {
                Text(PlanStep.Status.done.label).hidden()
                Text(label)
            }.font(.caption).foregroundStyle(color).fixedSize()
            Text(verbatim: step.title).font(.callout)
                .foregroundStyle(step.status == .doing ? ReviewColor.text : ReviewColor.body)
                .lineLimit(expanded ? nil : 1)
            if let assignee = step.assignee {
                AgentIdentityLabel(source: assignee).font(.caption).foregroundStyle(ReviewColor.muted).fixedSize()
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .cueTooltip(step.description)
        .accessibilityElement(children: .ignore).accessibilityLabel(label + " · " + step.description)
    }
}

struct SharedPlanView: View {
    let project, thread: String
    @Environment(\.discussionPlan) private var snapshot
    private var state: PlanState { snapshot ?? PlanState() }
    @State private var editing = false
    @State private var recipient = Agent.claude
    @State private var instruction = ""
    @State private var base = 0
    @State private var submitting = false
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if state.revision > 0 {
                AgentIdentityLabel(source: state.author, title: String(localized: "Version \(state.revision) · \(state.author)")).font(.caption).foregroundStyle(ReviewColor.muted)
                    .cueTooltip(state.date?.formatted() ?? "")
                ForEach(state.steps.indices, id: \.self) { i in
                    let step = state.steps[i]
                    HStack(alignment: .top, spacing: 7) {
                        TablerIcon(step.status.icon, size: 15)
                            .foregroundStyle(step.status == .doing ? ReviewColor.saffron : ReviewColor.muted)
                        Text(verbatim: step.description).font(.callout).fixedSize(horizontal: false, vertical: true)
                    }.cueTooltip(step.status.label).accessibilityElement(children: .ignore)
                        .accessibilityLabel(step.status.label + " · " + step.description)
                }
            }
            if let working = state.working {
                AgentIdentityLabel(source: working, title: String(localized: "\(working) is updating the plan…")).font(.callout)
            } else if editing && !ModelChoices.shared.installed.isEmpty {
                Picker(String(localized: "Agent"), selection: $recipient) {
                    ForEach(ModelChoices.shared.installed) { AgentIdentityLabel($0).tag($0) }
                }.pickerStyle(.menu)
                TextField(String(localized: "Plan instructions"), text: $instruction, axis: .vertical)
                    .textFieldStyle(.roundedBorder).lineLimit(2...5)
                Text(String(localized: "This agent will receive the plan and your instructions.")).font(.caption).foregroundStyle(ReviewColor.muted)
                HStack {
                    Button(String(localized: "Cancel")) { editing = false }.buttonStyle(.borderless)
                    Spacer()
                    Button(String(localized: "Ask \(recipient.rawValue)"), action: submit)
                        .buttonStyle(CuePrimaryAction())
                        .disabled(submitting || !ModelChoices.shared.installed.contains(recipient) || instruction.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || instruction.count > 4000)
                }
            } else if snapshot != nil {
                Button {
                    recipient = ModelChoices.shared.installed.first ?? .claude
                    base = state.revision
                    editing = true
                } label: {
                    Label(state.revision == 0 ? String(localized: "Create Plan…") : String(localized: "Update…"), tabler: "checklist", size: 15)
                }.disabled(submitting || ModelChoices.shared.installed.isEmpty)
            }
            if let detail = error ?? state.error {
                Label(detail, tabler: "alert-circle", size: 14).font(.callout).foregroundStyle(ReviewColor.saffron)
            }
        }
    }

    private func submit() {
        guard !submitting else { return }
        guard base == state.revision else {
            base = state.revision
            error = String(localized: "The plan changed. Review the new version before resending your instructions.")
            return
        }
        let request = ["id": UUID().uuidString, "project": project, "thread": thread, "base": String(base),
                       "agent": recipient.rawValue, "instruction": instruction,
                       "model": ModelChoices.shared.values[recipient.rawValue] ?? ""]
        submitting = true
        error = nil
        Task {
            defer { submitting = false }
            do {
                try await Task.detached(priority: .utility) { try runSharedPlanUpdate(request: request) }.value
                editing = false
                instruction = ""
            } catch { self.error = error.localizedDescription }
        }
    }
}

private struct ParallelResults: View {
    @Environment(\.discussionPlan) private var plan
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Text(String(localized: "Parallel work")).font(.title2.weight(.semibold))
                Spacer()
                Button(String(localized: "Close")) { dismiss() }.keyboardShortcut(.cancelAction)
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    let jobs = plan?.parallel ?? []
                    ForEach(Array(jobs.enumerated()), id: \.element.id) { index, job in
                        if index > 0 && jobs[index - 1].request != job.request { Divider() }
                        ParallelResultRow(job: job)
                    }
                }
            }
        }.padding(22).frame(minWidth: 460, idealWidth: 590, maxWidth: 720, minHeight: 280, idealHeight: 420)
    }
}

private struct ParallelResultRow: View {
    let job: ParallelStep
    @State private var expanded = false
    @State private var summary = ""
    @State private var files = [ParallelFile]()
    @State private var applying: String?
    @State private var error: String?

    private nonisolated static func detail(_ job: ParallelStep) throws -> (String, [ParallelFile]) {
        let db = try ActivityDatabase(file: LocalMail.relay.appending(path: "runtime.sqlite3"))
        var summary = ""
        var files = [ParallelFile]()
        try db.read("SELECT summary FROM parallel_steps WHERE id=? AND project=? AND thread=?",
                    [String(job.id), job.project, job.thread]) { summary = $0.string(0) ?? "" }
        try db.read("SELECT path,diff,applied FROM parallel_files WHERE job=? AND candidate IS NOT NULL ORDER BY path",
                    [String(job.id)]) { row in
            if let path = row.string(0), let diff = row.string(1) {
                files.append(.init(path: path, diff: diff, applied: row.number(2) == 1))
            }
        }
        return (summary, files)
    }

    var body: some View {
        DisclosureGroup(isExpanded: $expanded) {
            VStack(alignment: .leading, spacing: 10) {
                if !summary.isEmpty { Text(verbatim: summary).font(.callout).textSelection(.enabled) }
                ForEach(files) { file in
                    VStack(alignment: .leading, spacing: 6) {
                        Text(verbatim: file.path).font(.callout.weight(.medium))
                        ScrollView([.vertical, .horizontal]) {
                            Text(verbatim: file.diff).font(.system(.caption, design: .monospaced)).textSelection(.enabled)
                        }.frame(maxHeight: 210)
                        Button(file.applied ? String(localized: "Applied") : String(localized: "Apply to Project")) { apply(file) }
                            .disabled(job.status != "ready" || file.applied || applying != nil)
                    }
                }
                if let error { Label(error, tabler: "alert-circle", size: 14).font(.callout).foregroundStyle(.red) }
            }.frame(maxWidth: .infinity, alignment: .leading)
                .task(id: job) { await refresh() }
        } label: {
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    AgentIdentityLabel(source: job.agent).font(.caption.weight(.medium))
                    Spacer()
                    Text(job.statusLabel).font(.caption).foregroundStyle(ReviewColor.muted)
                }
                Text(verbatim: job.title).font(.body)
            }
        }
    }

    private func refresh() async {
        do {
            let result = try await Task.detached(priority: .utility) { try Self.detail(job) }.value
            guard !Task.isCancelled else { return }
            (summary, files) = result
        } catch { self.error = error.localizedDescription }
    }

    private func apply(_ file: ParallelFile) {
        applying = file.path
        error = nil
        Task {
            defer { applying = nil }
            do {
                try await Mailbox().command("--apply-parallel-file", values: [
                    "project": job.project, "thread": job.thread, "job": String(job.id), "path": file.path
                ])
                await refresh()
            } catch { self.error = error.localizedDescription }
        }
    }
}

nonisolated private func runSharedPlanUpdate(request: [String: String]) throws {
    guard let helper = Bundle.main.url(forResource: "shared_plan", withExtension: "py") else {
        throw MailError(String(localized: "The requested component could not be found."))
    }
    let proc = Process(), input = Pipe(), errors = Pipe()
    proc.executableURL = try LocalMail.python.get()
    proc.arguments = ["-IB", helper.path]
    var env = LocalMail.processEnvironment
    env["PATH"] = LocalMail.executablePath
    proc.environment = env
    proc.currentDirectoryURL = FileManager.default.temporaryDirectory
    proc.standardInput = input
    proc.standardOutput = FileHandle.nullDevice
    proc.standardError = errors
    try proc.run()
    defer { try? input.fileHandleForWriting.close() }
    try input.fileHandleForWriting.write(contentsOf: JSONEncoder().encode(request))
    try input.fileHandleForWriting.close()
    let diagnostic = errors.fileHandleForReading.readDataToEndOfFile()
    proc.waitUntilExit()
    if proc.terminationStatus != 0 {
        if proc.terminationStatus == 1,
           let detail = String(decoding: diagnostic, as: UTF8.self).split(separator: "\n").last {
            throw MailError(String(detail.prefix(400)))
        }
        throw MailError(String(localized: "The request failed. You can try again."))
    }
}
