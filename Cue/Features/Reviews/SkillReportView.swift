import Darwin
import Foundation
import SwiftUI

struct SkillRun: Identifiable {
    struct Report: Decodable {
        let level: String
        let findings: [Finding]
    }

    struct Finding: Decodable {
        let file, shortSummary, summary, failureScenario, category, verdict: String
        let line: Int
        let outcome: String?

        var verdictLabel: String {
            switch verdict {
            case "CONFIRMED": String(localized: "Confirmed")
            case "PLAUSIBLE": String(localized: "Plausible")
            default: String(localized: "Reported")
            }
        }

        var status: String {
            switch outcome {
            case "fixed": String(localized: "Fixed")
            case "skipped": String(localized: "Dismissed")
            case "no_change_needed": String(localized: "Unchanged")
            default: String(localized: "Open")
            }
        }
    }

    struct Observation: Decodable, Hashable {
        let skill, evidence, scope: String

        var label: String {
            let action = evidence == "invoked" ? String(localized: "Skill invocation confirmed") : String(localized: "SKILL.md read confirmed")
            switch scope {
            case "project", "repo", "local": return String(localized: "\(action) · Project")
            case "user": return String(localized: "\(action) · User")
            case "system": return String(localized: "\(action) · System")
            default: return action
            }
        }
    }

    struct Phase: Identifiable {
        let id: String
        let tasks: [ActivityTask]
        let question, response: String?
    }

    let id: String
    let requestID: Int
    let agent, skill: String
    let selected: Bool
    var status: String
    var parentMessageID: Int?
    var detail: String?
    var phases: [Phase] = []
    var observations: [Observation] = []
    var expectsReport = false
    var report: Report?
    var reportTurnID: String?

    var usesWalkthrough: Bool { selected && ["code-quality", "code-review"].contains(skill) }
    var statusLabel: String { status == "answered" ? String(localized: "Reply received") : activityStatus(status) }

    static func load(project: Project, requests: [Int]) async throws -> [SkillRun] {
        try await Task.detached(priority: .utility) {
            let url = LocalMail.relay.appending(path: "runtime.sqlite3")
            guard !requests.isEmpty, FileManager.default.fileExists(atPath: url.path) else { return [] }
            return try read(ActivityDatabase(file: url), project: project.directory, requests: requests)
        }.value
    }

    static func read(_ db: ActivityDatabase, project: String, requests: [Int]) throws -> [Self] {
        var tables: Set<String> = []
        try db.read("SELECT name FROM sqlite_master WHERE type='table'") { row in
            if let name = row.string(0) { tables.insert(name) }
        }
        guard !requests.isEmpty, tables.contains("skill_runs") else { return [] }
        let hasQuestions = tables.isSuperset(of: ["chat_turns", "chat_questions"])
        let hasObservations = tables.contains("skill_observations")
        let observationRows = """
            (SELECT json_group_array(json_object('skill', o.skill, 'evidence', o.evidence, 'scope', o.scope))
             FROM skill_observations o WHERE o.turn_id=t.id)
            """
        let ids = requests.map(String.init).joined(separator: ",")
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        struct Continuation: Hashable {
            let request, parent: Int
            let agent, skill: String
        }
        var waiting: [Continuation: Int] = [:]
        var runs: [Self] = []
        try db.read("""
            SELECT t.id,t.request_id,t.agent,s.skill,t.status,t.detail,t.tasks,s.expects_report,s.report,t.owner_pid,
                   \(hasQuestions ? "c.parent,json_extract(q.payload,'$.title'),q.response" : "NULL,NULL,NULL"),
                   \(hasObservations ? observationRows : "'[]'")
            FROM turns t LEFT JOIN skill_runs s ON s.turn_id=t.id
            \(hasQuestions ? "LEFT JOIN chat_turns c ON c.turn_id=t.id LEFT JOIN chat_questions q ON q.turn_id=t.id" : "")
            WHERE t.project=? AND t.receipt=0 AND t.request_id IN (\(ids))
              AND (s.turn_id IS NOT NULL \(hasObservations ? "OR EXISTS (SELECT 1 FROM skill_observations o WHERE o.turn_id=t.id)" : ""))
            ORDER BY t.started,t.id
            """, [project]) { row in
            guard let turn = row.string(0), let request = row.number(1), let agent = row.string(2),
                  var status = row.string(4) else { return }
            if status == "running", let pid = row.number(9).flatMap(Int32.init(exactly:)), pid > 0,
               kill(pid, 0) == -1, errno == ESRCH { status = "interrupted" }
            let question = row.string(11)
            let response = row.string(12)
            if question != nil && response != nil { status = "answered" }

            let observations = try decoder.decode([Observation].self, from: Data((row.string(13) ?? "[]").utf8))
            let selectedSkill = row.string(3)
            if let skill = selectedSkill {
                let key = row.number(10).map { Continuation(request: request, parent: $0, agent: agent, skill: skill) }
                let index = key.flatMap { waiting.removeValue(forKey: $0) } ?? runs.count
                if index == runs.count {
                    runs.append(Self(id: turn, requestID: request, agent: agent, skill: skill, selected: true, status: status))
                }
                let tasks = try decoder.decode([ActivityTask].self, from: Data((row.string(6) ?? "[]").utf8))
                runs[index].phases.append(Phase(id: turn, tasks: tasks.filter { $0.title != "StructuredOutput" },
                                                question: question, response: response))
                runs[index].parentMessageID = row.number(10)
                runs[index].status = status
                runs[index].detail = row.string(5)
                runs[index].expectsReport = row.number(7) == 1
                if let raw = row.string(8) {
                    runs[index].report = try decoder.decode(Report.self, from: Data(raw.utf8))
                    runs[index].reportTurnID = turn
                }
                for observation in observations where observation.skill == skill && !runs[index].observations.contains(observation) {
                    runs[index].observations.append(observation)
                }
                if let key, response != nil { waiting[key] = index }
            }
            let others = Dictionary(grouping: observations.filter { $0.skill != selectedSkill }, by: \.skill)
            for skill in others.keys.sorted() {
                runs.append(Self(id: turn + "/" + skill, requestID: request, agent: agent, skill: skill,
                                 selected: false, status: status, parentMessageID: row.number(10), observations: others[skill] ?? []))
            }
        }
        return runs
    }

}

struct SkillReportView: View {
    let run: SkillRun
    let directory: String
    var showsAgent = false
    @State private var expandedRow: Int?

    var body: some View {
        if run.usesWalkthrough {
            ReviewCard(run: run, directory: directory)
        } else {
            DisclosureGroup {
                skillDetails
            } label: {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 8) { skillName; evidenceLabel }
                    VStack(alignment: .leading, spacing: 3) { skillName; evidenceLabel }
                }
            }
            .font(.caption)
            .padding(.leading, 10)
            .overlay(alignment: .leading) { Rectangle().fill(ReviewColor.border).frame(width: 2) }
            .tint(ReviewColor.muted)
        }
    }

    private var skillName: some View {
        HStack(spacing: 6) {
            if showsAgent { AgentIdentityLabel(source: run.agent) }
            Text(verbatim: "/" + run.skill).font(.caption.monospaced())
        }
    }

    @ViewBuilder private var evidenceLabel: some View {
        if run.observations.contains(where: { $0.evidence == "invoked" }) {
            Label(String(localized: "Invocation confirmed"), tabler: "circle-check", size: 14)
                .foregroundStyle(ReviewColor.green)
        } else if run.observations.contains(where: { $0.evidence == "read" }) {
            Label(String(localized: "Instructions read"), tabler: "book", size: 14)
                .foregroundStyle(ReviewColor.green)
        } else {
            Label(String(localized: "Usage unconfirmed"), tabler: "circle", size: 14)
                .foregroundStyle(ReviewColor.muted)
        }
    }

    private var skillDetails: some View {
        VStack(alignment: .leading, spacing: 8) {
            SkillOrigin(run: run)
            Text(run.statusLabel).foregroundStyle(ReviewColor.muted)
            if let report = run.report {
                let count = report.findings.count
                if count == 0 {
                    Label(String(localized: "No issues reported"), tabler: "circle-check", size: 15)
                } else {
                    let reviewed = report.findings.filter { $0.outcome != nil }.count
                    Text("Findings: \(count) · Reviewed: \(reviewed)")
                        .font(.subheadline.weight(.medium))
                    findingsTable(report.findings)
                }
            } else if run.expectsReport && run.status == "completed" {
                Label(String(localized: "The agent finished without publishing a table."), tabler: "info-circle", size: 14).foregroundStyle(ReviewColor.muted)
            }
            if run.status == "running", let current = run.phases.last?.tasks.last(where: { $0.status == "running" }) {
                Text(current.title).font(.callout).lineLimit(2)
            }
            SkillHistory(run: run)
            if let detail = run.detail, ["failed", "interrupted", "cancelled"].contains(run.status) {
                Label(detail, tabler: "alert-circle", size: 14).font(.callout).foregroundStyle(ReviewColor.saffron)
            }
        }
        .padding(.vertical, 4).frame(maxWidth: .infinity, alignment: .leading)
    }

    private func findingsTable(_ findings: [SkillRun.Finding]) -> some View {
        Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 8) {
            GridRow {
                Text("Finding")
                Text("Location")
                Text("Status")
            }.font(.caption.weight(.medium)).foregroundStyle(ReviewColor.muted)
            ForEach(findings.indices, id: \.self) { index in
                let item = findings[index]
                Divider().gridCellUnsizedAxes(.horizontal)
                GridRow(alignment: .top) {
                    Button {
                        expandedRow = expandedRow == index ? nil : index
                    } label: {
                        HStack(alignment: .firstTextBaseline, spacing: 4) {
                            TablerIcon(expandedRow == index ? "chevron-down" : "chevron-right", size: 12)
                            Text(item.shortSummary).multilineTextAlignment(.leading)
                        }
                    }.buttonStyle(WorkspaceRowStyle()).accessibilityValue(expandedRow == index ? String(localized: "Expanded") : String(localized: "Collapsed"))
                    Text("\((item.file as NSString).lastPathComponent):\(item.line)")
                        .lineLimit(2).truncationMode(.middle).cueTooltip(item.file)
                    Text(item.status)
                }.font(.callout)
                if expandedRow == index {
                    VStack(alignment: .leading, spacing: 5) {
                        Text("\(item.file):\(item.line) · \(item.category) · \(item.verdictLabel)")
                            .font(.caption).foregroundStyle(ReviewColor.muted)
                        Text(item.summary)
                        if !item.failureScenario.isEmpty { Text(item.failureScenario).foregroundStyle(ReviewColor.muted) }
                    }.textSelection(.enabled).font(.callout).frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
    }
}

private struct SkillOrigin: View {
    let run: SkillRun
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            if run.selected { Text("Selected in Cue") }
            if run.observations.isEmpty { Text("Cue has no recorded read or invocation for this skill.") }
            ForEach(run.observations, id: \.self) { Text($0.label) }
        }.font(.caption).foregroundStyle(ReviewColor.muted)
    }
}

private struct SkillHistory: View {
    let run: SkillRun
    @State private var expanded = false

    var body: some View {
        if run.phases.count > 1 || run.phases.contains(where: { !$0.tasks.isEmpty || $0.question != nil }) {
            DisclosureGroup(String(localized: "Timeline"), isExpanded: $expanded) {
                VStack(alignment: .leading, spacing: 10) {
                    ForEach(Array(run.phases.enumerated()), id: \.element.id) { index, phase in
                        VStack(alignment: .leading, spacing: 5) {
                            if run.phases.count > 1 {
                                Text(index == 0 ? String(localized: "Initial request") : String(localized: "Follow-up \(index)")).fontWeight(.semibold)
                            }
                            ForEach(phase.tasks) { task in
                                HStack(alignment: .firstTextBaseline) {
                                    Text(task.title)
                                    Spacer(minLength: 4)
                                    Text(activityStatus(task.status)).foregroundStyle(ReviewColor.muted)
                                }
                            }
                            if let question = phase.question {
                                Text(question).fontWeight(.medium)
                                Text(phase.response.map { String(localized: "Your reply · \($0)") } ?? String(localized: "Waiting for your reply"))
                                    .foregroundStyle(ReviewColor.body)
                            }
                        }
                    }
                }.padding(.top, 5).textSelection(.enabled)
            }.font(.callout)
        }
    }
}

private extension SkillRun.Finding {
    struct ReadingKey: Codable, Hashable {
        let file: String
        let line: Int
        let title: String
    }

    var readingKey: ReadingKey { ReadingKey(file: file, line: line, title: shortSummary) }
}

private struct ReviewButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var enabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.body).padding(.horizontal, 10).frame(minHeight: 30)
            .foregroundStyle(ReviewColor.text)
            .background(configuration.isPressed ? ReviewColor.selected : ReviewColor.button,
                        in: RoundedRectangle(cornerRadius: 6))
            .overlay { RoundedRectangle(cornerRadius: 6).strokeBorder(ReviewColor.buttonEdge) }
            .opacity(enabled ? 1 : 0.34)
    }
}

private struct ReviewCard: View {
    let run: SkillRun
    let directory: String

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Browse findings").font(.system(size: 21, weight: .semibold)).tracking(-0.65)
                        .accessibilityAddTraits(.isHeader)
                    AgentIdentityLabel(source: run.agent, title: "\(run.agent) · /\(run.skill)").font(.system(size: 13)).foregroundStyle(ReviewColor.muted)
                    SkillOrigin(run: run)
                }
                Spacer(minLength: 4)
                Label(run.statusLabel, tabler: activityIcon(run.status), size: 15)
                    .font(.system(size: 12))
                    .foregroundStyle(run.status == "completed" ? ReviewColor.green : ReviewColor.muted)
            }
            .padding(.horizontal, 22).padding(.top, 19).padding(.bottom, 15)
            ReviewColor.rule
            if let report = run.report, !report.findings.isEmpty {
                FindingWalkthrough(findings: report.findings, directory: directory, runID: run.reportTurnID ?? run.id, completed: run.status == "completed")
            } else {
                Text(statusDescription)
                    .foregroundStyle(ReviewColor.body).padding(20)
            }
            SkillHistory(run: run)
                .padding(.horizontal, 20).padding(.bottom, 12)
        }
        .foregroundStyle(ReviewColor.text)
        .cuePanel()
    }

    private var statusDescription: String {
        if run.report != nil { return String(localized: "No issues reported") }
        if run.status == "running" {
            return run.phases.last?.tasks.last(where: { $0.status == "running" })?.title ?? String(localized: "Reviewing…")
        }
        return run.detail ?? (run.status == "completed" ? String(localized: "The agent finished without reporting findings.") : run.statusLabel)
    }
}

private struct FindingWalkthrough: View {
    typealias Finding = SkillRun.Finding

    let findings: [Finding]
    let directory: String
    let runID: String
    let completed: Bool
    @State private var selected: Finding.ReadingKey?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var width: CGFloat = 836
    @AppStorage private var savedMarks: Data

    init(findings: [Finding], directory: String, runID: String, completed: Bool) {
        self.runID = runID
        self.completed = completed
        self.findings = findings
        self.directory = directory
        _savedMarks = AppStorage(wrappedValue: Data(), "cue.review.seen." + runID)
    }

    private var compact: Bool { width < 600 }

    var body: some View {
        let marks = (try? JSONDecoder().decode(Set<Finding.ReadingKey>.self, from: savedMarks)) ?? []
        let index = findings.firstIndex { $0.readingKey == selected } ?? 0
        let item = findings[index]
        let seen = marks.contains(item.readingKey)
        let sideWidth = (width * 0.34).rounded()
        VStack(spacing: 0) {
            if compact {
                choices(index: index, marks: marks)
                ReviewColor.rule
            }
            VStack(alignment: .leading, spacing: 0) {
                HStack(alignment: .firstTextBaseline) {
                    Label(String(localized: "Line \(item.line)"), tabler: "code", size: 15)
                        .font(.system(size: 12, design: .monospaced))
                        .cueTooltip("\(item.file):\(item.line)").accessibilityLabel(String(localized: "\(item.file), line \(item.line)"))
                    Spacer(minLength: 6)
                    Text(item.category)
                        .font(.system(size: 12)).cueTooltip("\(item.verdictLabel) · \(item.status)")
                }.foregroundStyle(ReviewColor.muted)
                TranscriptText(item.shortSummary, style: .findingTitle, accessibilityName: String(localized: "Finding"))
                    .padding(.top, 14)
                if item.summary != item.shortSummary {
                    MarkdownParagraph(value: item.summary, accessibilityName: String(localized: "Finding"), style: .finding).font(.system(size: 15))
                        .foregroundStyle(ReviewColor.body).padding(.top, 8)
                }
                FindingSource(directory: directory, finding: item).id(item.readingKey).padding(.vertical, 13)
                if !item.failureScenario.isEmpty {
                    MarkdownParagraph(value: item.failureScenario, accessibilityName: String(localized: "Finding"), style: .finding).font(.system(size: 15))
                        .foregroundStyle(ReviewColor.body).padding(.bottom, 14)
                }
                HStack {
                    Button(seen ? String(localized: "Mark as unread") : String(localized: "Mark as read")) {
                        var updated = marks
                        if seen { updated.remove(item.readingKey) } else { updated.insert(item.readingKey) }
                        if let data = try? JSONEncoder().encode(updated) { savedMarks = data }
                    }
                    if item.outcome != nil { Text(item.status).font(.caption).foregroundStyle(ReviewColor.muted) }
                }
                if completed, item.file.hasSuffix(".swift"), item.outcome != "fixed" {
                    FindingCorrection(runID: runID, index: index)
                        .id("\(runID)-\(index)").padding(.top, 12)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(compact ? 16 : 23)
            .padding(.leading, compact ? 0 : sideWidth)
            .overlay(alignment: .leading) {
                if !compact {
                    choices(index: index, marks: marks).frame(width: sideWidth)
                        .overlay(alignment: .trailing) { Rectangle().fill(ReviewColor.border).frame(width: 1) }
                }
            }
            ReviewColor.rule
            HStack(spacing: 6) {
                let readCount = findings.filter { marks.contains($0.readingKey) }.count
                Text(String(localized: "Read: \(readCount) / \(findings.count)"))
                    .contentTransition(reduceMotion ? .identity : .numericText(value: Double(readCount)))
                    .animation(reduceMotion ? nil : CueMotion.reveal, value: readCount)
                Spacer(minLength: 4)
                Text(String(localized: "\(index + 1) of \(findings.count)")).padding(.trailing, 5)
                Button { selected = findings[index - 1].readingKey } label: { TablerIcon("arrow-left", size: 13) }
                    .disabled(index == 0).accessibilityLabel("Previous finding").cueTooltip(String(localized: "Previous finding"))
                Button { selected = findings[index + 1].readingKey } label: { TablerIcon("arrow-right", size: 13) }
                    .disabled(index == findings.count - 1).accessibilityLabel("Next finding").cueTooltip(String(localized: "Next finding"))
            }
            .font(.system(size: 12)).monospacedDigit().foregroundStyle(ReviewColor.muted)
            .padding(.horizontal, compact ? 10 : 20).padding(.vertical, 11)
        }
        .buttonStyle(ReviewButtonStyle())
        .onGeometryChange(for: CGFloat.self) { $0.size.width.rounded() } action: { width = $0 }
    }

    private func choices(index: Int, marks: Set<Finding.ReadingKey>) -> some View {
        ScrollViewReader { reader in
            ScrollView(compact ? .horizontal : .vertical) {
                let layout = compact ? AnyLayout(HStackLayout(spacing: 0)) : AnyLayout(VStackLayout(spacing: 0))
                layout {
                    ForEach(findings.indices, id: \.self) { position in
                        let entry = findings[position]
                        let seen = marks.contains(entry.readingKey)
                        Button { selected = entry.readingKey } label: {
                            HStack(alignment: .firstTextBaseline, spacing: 8) {
                                Group {
                                    if seen { TablerIcon("check", size: 13) }
                                    else { Text(String(format: "%02d", position + 1)) }
                                }
                                .font(.system(size: 11, design: .monospaced)).foregroundStyle(ReviewColor.saffron)
                                if !compact {
                                    Text(entry.shortSummary).font(.system(size: 13)).lineLimit(3)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                }
                            }.padding(.vertical, 10).padding(.horizontal, 8)
                                .background(position == index ? ReviewColor.selected : .clear,
                                            in: RoundedRectangle(cornerRadius: 6))
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(WorkspaceRowStyle())
                        .accessibilityLabel(entry.shortSummary).accessibilityValue(seen ? String(localized: "Read") : String(localized: "Unread"))
                        .accessibilityAddTraits(position == index ? .isSelected : [])
                        .cueTooltip(entry.shortSummary).id(position)
                    }
                }.padding(10)
            }
            .fixedSize(horizontal: false, vertical: compact)
            .scrollBounceBehavior(.basedOnSize)
            .onChange(of: index) { _, value in reader.scrollTo(value) }
        }.background(ReviewColor.list)
    }
}

private struct FindingSource: View {
    let directory: String
    let finding: SkillRun.Finding
    @State private var line: String?

    var body: some View {
        VStack(alignment: .leading) {
            if let line {
                ScrollView(.horizontal) {
                    TranscriptText(line, style: .sourceLine, accessibilityName: String(localized: "Current source, line \(finding.line)"))
                        .foregroundStyle(ReviewColor.codeInk).padding(12)
                }
                .scrollBounceBehavior(.basedOnSize).background(ReviewColor.code)
                .overlay(alignment: .leading) { Rectangle().fill(ReviewColor.codeEdge).frame(width: 2) }
                .cueTooltip(String(localized: "Line in the current file"))
            } else {
                Text("Line preview unavailable").font(.caption).foregroundStyle(ReviewColor.muted)
            }
        }
        .task {
            let url = URL(fileURLWithPath: directory).appending(path: finding.file)
            guard finding.line > 0,
                  case let .text(text, truncated) = try? await WorkspaceDisk.preview(url, directory: directory) else { return }
            let lines = text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
            let index = finding.line - 1
            guard lines.indices.contains(index), !(truncated && index == lines.count - 1), !Task.isCancelled else { return }
            let snippet = lines[index].trimmingCharacters(in: .whitespaces)
            if !snippet.isEmpty { line = String(snippet.prefix(500)) }
        }
    }
}
