import SwiftUI

struct QuotaWindow: Decodable, Identifiable {
    let id, bucket, slot: String
    let minutes: Int?
    let percent, reset: Double?
    var status: String?
    var recorded: Double?
}

struct CodexAccount: Decodable {
    let windows: [QuotaWindow]
    let checked: Double
    var error: String?
}

extension QuotaWindow {
    var title: String {
        guard !slot.isEmpty else { return bucket }
        let duration: String
        if let minutes = minutes, minutes > 0 {
            if minutes.isMultiple(of: 1440) { duration = String(localized: "\(minutes / 1440) d") }
            else if minutes.isMultiple(of: 60) { duration = String(localized: "\(minutes / 60) h") }
            else { duration = String(localized: "\(minutes) min") }
        } else { duration = slot == "primary" ? String(localized: "Primary window") : String(localized: "Secondary window") }
        return bucket.lowercased() == "codex" ? duration : "\(bucket) · \(duration)"
    }
}

struct QuotaRow: View {
    let window: QuotaWindow
    let source: String?
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(window.title).font(.callout.weight(.medium))
            if let percent = window.percent {
                Text(String(localized: "\((percent / 100).formatted(.percent.precision(.fractionLength(0...1)))) used"))
                    .font(.callout.monospacedDigit())
                ProgressView(value: min(100, max(0, percent)), total: 100).accessibilityHidden(true)
            } else {
                Text("Percentage unavailable").font(.callout)
            }
            if let status = window.status {
                let statuses = ["allowed": String(localized: "Available"), "allowed_warning": String(localized: "Near limit"), "rejected": String(localized: "Limit reached")]
                Text(statuses[status] ?? status).font(.callout)
            }
            if let reset = window.reset {
                let date = Date(timeIntervalSince1970: reset).formatted(date: .abbreviated, time: .shortened)
                Text(reset > Date.now.timeIntervalSince1970 ? String(localized: "Resets on \(date)") : String(localized: "Observed window ended on \(date)"))
                    .font(.callout).foregroundStyle(ReviewColor.muted)
            } else {
                Text("Reset date unavailable").font(.callout).foregroundStyle(ReviewColor.muted)
            }
            if let source { Text(source).font(.callout).foregroundStyle(ReviewColor.muted) }
        }.accessibilityElement(children: .combine)
    }
}

struct CodexPlanLimits: View {
    let account: CodexAccount?

    var body: some View {
        if let account {
            if let error = account.error { Text(error).font(.callout) }
            else if account.windows.isEmpty { Text("No usage windows reported.").font(.callout) }
            ForEach(account.windows) { window in QuotaRow(window: window, source: nil) }
            Text(String(localized: "Codex server · \(Date(timeIntervalSince1970: account.checked).formatted(date: .abbreviated, time: .shortened))"))
                .font(.callout).foregroundStyle(ReviewColor.muted)
        } else {
            ProgressView("Loading account…").controlSize(.small)
        }
    }
}

struct CodexReplyUsage {
    let input, output: Int
    let cached: Int?
    let model: String?
}

private struct CodexContext: Decodable {
    let used, window: Int
    var fraction: Double { min(1, Double(used) / Double(window)) }
    var description: String { String(localized: "\(used.formatted()) of \(window.formatted()) tokens") }
    var percent: String { fraction.formatted(.percent.precision(.fractionLength(0...1))) }
}

struct CodexUsageButton: View {
    let project: Project
    let messageIDs: [Int]
    var inlineTitle: String? = nil
    @State private var context: CodexContext?
    @State private var note = String(localized: "Context is available after Cue measures a Codex reply.")

    var body: some View {
        UsageRing(label: String(localized: "Codex context and limits"),
                  summary: context.map { String(localized: "Codex context · \($0.description) (\($0.percent))") } ?? note,
                  fraction: context?.fraction, inlineTitle: inlineTitle) {
            CodexUsageDetails(project: project, messageIDs: messageIDs, context: context, note: note)
        }
        .task(id: messageIDs) {
            context = nil
            note = String(localized: "Context is available after Cue measures a Codex reply.")
            guard !messageIDs.isEmpty else { return }
            struct Report: Decodable { let context: CodexContext? }
            let ids = messageIDs.map(String.init).joined(separator: ",")
            do {
                let report = try await LocalMail.report(Report.self, arguments: ["--codex-context", project.directory, ids])
                guard !Task.isCancelled else { return }
                context = report.context
            } catch {
                guard !Task.isCancelled else { return }
                note = String(localized: "Couldn’t read Codex context.")
            }
        }
    }
}

private struct CodexUsageDetails: View {
    let project: Project
    let messageIDs: [Int]
    let context: CodexContext?
    let note: String
    @State private var account: CodexAccount?
    @State private var reply: CodexReplyUsage?
    @State private var replyNote = String(localized: "Loading measurement…")

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            AgentIdentityLabel(.codex, title: String(localized: "Codex context")).font(.headline).accessibilityAddTraits(.isHeader)
            if let context {
                VStack(alignment: .leading, spacing: 4) {
                    Text(context.description).font(.body.monospacedDigit())
                    ProgressView(value: context.fraction).accessibilityHidden(true)
                    Text(String(localized: "\(context.percent) of the window used")).font(.caption)
                }.accessibilityElement(children: .combine)
            } else {
                Text(note).font(.callout).foregroundStyle(ReviewColor.muted)
            }
            Divider()
            Text("Last Codex reply").font(.headline).accessibilityAddTraits(.isHeader)
            if let reply {
                Text(String(localized: "\((reply.input + reply.output).formatted()) tokens")).font(.body.monospacedDigit())
                Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 4) {
                    GridRow { Text("Input"); Text(reply.input.formatted()).gridColumnAlignment(.trailing) }
                    if let cached = reply.cached { GridRow { Text("Cached input"); Text(cached.formatted()) } }
                    GridRow { Text("Output"); Text(reply.output.formatted()) }
                }.font(.caption).monospacedDigit()
                if let model = reply.model { Text(model).font(.caption).foregroundStyle(ReviewColor.muted) }
            } else {
                Text(replyNote).font(.caption).foregroundStyle(ReviewColor.muted)
            }
            Divider()
            Text("Subscription limits").font(.headline).accessibilityAddTraits(.isHeader)
            CodexPlanLimits(account: account)
        }
        .task {
            account = (try? await LocalMail.report(CodexAccount.self))
                ?? CodexAccount(windows: [], checked: Date.now.timeIntervalSince1970,
                                error: String(localized: "Couldn’t read Codex limits."))
        }
        .task(id: messageIDs) {
            reply = nil
            replyNote = String(localized: "Loading measurement…")
            do {
                let latest = try await LocalMail.latestCodexReply(project: project, messageIDs: messageIDs)
                guard !Task.isCancelled else { return }
                reply = latest
                replyNote = String(localized: "No measured Codex replies in this conversation.")
            } catch {
                guard !Task.isCancelled else { return }
                replyNote = String(localized: "Couldn’t read token usage for this conversation.")
            }
        }
    }
}
