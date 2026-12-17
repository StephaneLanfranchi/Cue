import SwiftUI

/// Plan limits read live from Claude Code by `account_limits.py --claude-usage`.
struct ClaudeUsage: Decodable {
    struct Window: Decodable, Identifiable {
        let id, bucket: String
        let percent, reset: Double?
    }
    struct Extra: Decodable {
        let enabled: Bool
        let used, limit: Double
        let currency: String
    }
    var plan: String?
    var available = false
    var windows: [Window] = []
    var extra: Extra?
    var checked = Date.now.timeIntervalSince1970
    var error: String?
}

/// Context window of the latest Claude reply in a thread, from `account_limits.py --claude-context`.
struct ClaudeContextReport: Decodable {
    struct Context: Decodable {
        struct Category: Decodable, Identifiable {
            let id, name: String
            let tokens: Int
        }
        let used, window: Int
        let threshold: Int?
        let model: String?
        let categories: [Category]
        var fraction: Double { min(1, Double(used) / Double(window)) }
    }
    var context: Context?
    var error: String?
}

private func shortDate(_ unix: Double) -> String {
    Date(timeIntervalSince1970: unix).formatted(date: .abbreviated, time: .shortened)
}

struct ClaudePlanLimits: View {
    let usage: ClaudeUsage

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let error = usage.error {
                Text(error).font(.callout)
            } else if !usage.available {
                Text("Subscription limits don’t apply to this account.").font(.callout)
            } else if usage.windows.isEmpty {
                Text("No usage windows reported.").font(.callout)
            }
            ForEach(usage.windows) { window in
                VStack(alignment: .leading, spacing: 4) {
                    Text(window.bucket).font(.callout.weight(.medium))
                    if let percent = window.percent {
                        Text(String(localized: "\((percent / 100).formatted(.percent.precision(.fractionLength(0...1)))) used"))
                            .font(.callout.monospacedDigit())
                        ProgressView(value: min(100, max(0, percent)), total: 100).accessibilityHidden(true)
                    } else {
                        Text("Percentage unavailable").font(.callout)
                    }
                    if let reset = window.reset {
                        Text(String(localized: "Resets on \(shortDate(reset))")).font(.callout).foregroundStyle(ReviewColor.muted)
                    }
                }.accessibilityElement(children: .combine)
            }
            if let extra = usage.extra {
                let used = extra.used.formatted(.currency(code: extra.currency))
                let limit = extra.limit.formatted(.currency(code: extra.currency))
                Text(extra.enabled ? String(localized: "Extra credits · \(used) of \(limit)") : String(localized: "Extra credits · \(used) of \(limit) · disabled"))
                    .font(.callout)
            }
            Text(usage.plan.map { String(localized: "\($0.capitalized) plan · Checked on \(shortDate(usage.checked))") } ?? String(localized: "Checked on \(shortDate(usage.checked))"))
                .font(.callout).foregroundStyle(ReviewColor.muted)
        }
    }
}

/// Small ring for the composer, like the context indicator of the Claude app.
struct ClaudeContextButton: View {
    private struct Measure {
        let thread: Int?
        let report: ClaudeContextReport
    }

    let project: Project
    let messageIDs: [Int]
    var inlineTitle: String? = nil
    @State private var measure: Measure?

    private var report: ClaudeContextReport? {
        // A reading taken for another thread must not show while this one loads.
        measure?.thread == messageIDs.first ? measure?.report : nil
    }

    private var summary: String {
        guard let context = report?.context else {
            return report?.error ?? String(localized: "No measured Claude replies in this conversation")
        }
        let percent = context.fraction.formatted(.percent.precision(.fractionLength(0...1)))
        return String(localized: "Claude context · \(context.used.formatted()) of \(context.window.formatted()) tokens (\(percent))")
    }

    var body: some View {
        UsageRing(label: String(localized: "Claude context and limits"), summary: summary, fraction: report?.context?.fraction, inlineTitle: inlineTitle) {
            ClaudeUsageDetails(context: report?.context, note: report?.context == nil ? summary : nil)
        }
        .task(id: messageIDs) {
            guard !messageIDs.isEmpty else { return }
            let ids = messageIDs.map(String.init).joined(separator: ",")
            let latest = (try? await LocalMail.report(ClaudeContextReport.self,
                arguments: ["--claude-context", project.directory, ids]))
                ?? ClaudeContextReport(error: String(localized: "Couldn’t read context."))
            guard !Task.isCancelled else { return }
            measure = Measure(thread: messageIDs.first, report: latest)
        }
    }
}

private struct ClaudeUsageDetails: View {
    let context: ClaudeContextReport.Context?
    let note: String?
    @State private var usage: ClaudeUsage?

    private let names = ["system_prompt": String(localized: "System instructions"), "system_tools": String(localized: "System tools"),
                         "mcp_tools": String(localized: "MCP tools"), "mcp_instructions": String(localized: "MCP server instructions"),
                         "custom_agents": String(localized: "Custom agents"), "memory_files": String(localized: "Memory files"),
                         "skills": String(localized: "Skills"), "messages": String(localized: "Messages")]

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            AgentIdentityLabel(.claude, title: String(localized: "Claude context")).font(.headline).accessibilityAddTraits(.isHeader)
            if let context {
                VStack(alignment: .leading, spacing: 4) {
                    Text(String(localized: "\(context.used.formatted()) of \(context.window.formatted()) tokens"))
                        .font(.body.monospacedDigit())
                    ProgressView(value: context.fraction).accessibilityHidden(true)
                    Text(String(localized: "\(context.fraction.formatted(.percent.precision(.fractionLength(0...1)))) of the window used"))
                        .font(.caption)
                    if let threshold = context.threshold {
                        let share = (Double(threshold) / Double(context.window)).formatted(.percent.precision(.fractionLength(0)))
                        Text(String(localized: "Automatic summarization at \(threshold.formatted()) tokens (\(share))")).font(.caption)
                    } else {
                        Text("Automatic summarization off").font(.caption)
                    }
                    if let model = context.model { Text(model).font(.caption).foregroundStyle(ReviewColor.muted) }
                }.accessibilityElement(children: .combine)
                Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 4) {
                    ForEach(context.categories) { category in
                        GridRow {
                            Text(names[category.id] ?? category.name)
                            Text(category.tokens.formatted()).monospacedDigit().gridColumnAlignment(.trailing)
                        }.accessibilityElement(children: .combine)
                    }
                }.font(.caption)
            } else if let note {
                Text(note).font(.caption).foregroundStyle(ReviewColor.muted)
            }
            Divider()
            Text("Subscription limits").font(.headline).accessibilityAddTraits(.isHeader)
            if let usage { ClaudePlanLimits(usage: usage) }
            else { ProgressView("Loading account…").controlSize(.small) }
        }
        .task {
            usage = (try? await LocalMail.report(ClaudeUsage.self, arguments: ["--claude-usage"]))
                ?? ClaudeUsage(error: String(localized: "Couldn’t read Claude limits."))
        }
    }
}

struct UsageRing<Details: View>: View {
    let label: String
    let summary: String
    let fraction: Double?
    var inlineTitle: String? = nil
    @ViewBuilder let details: () -> Details
    @State private var showingDetails = false
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Button { showingDetails = true } label: {
            HStack(spacing: 6) {
                // The system circular indicator draws a dark disk at this size; a thin ring stays legible.
                ZStack {
                    if let fraction {
                        Circle().stroke(ReviewColor.composerEdge, lineWidth: 2)
                        Circle().trim(from: 0, to: min(1, max(0, fraction)))
                            .stroke(ReviewColor.saffron, style: StrokeStyle(lineWidth: 2, lineCap: .round))
                            .rotationEffect(.degrees(-90))
                    } else {
                        TablerIcon("chart-bar", size: 16).foregroundStyle(ReviewColor.muted)
                    }
                }
                .frame(width: 16, height: 16)
                .frame(width: 28, height: 28).contentShape(Rectangle())
                .accessibilityHidden(true)
                if let inlineTitle {
                    Text(inlineTitle)
                    Spacer()
                    Text(fraction?.formatted(.percent.precision(.fractionLength(0...1))) ?? "—")
                        .monospacedDigit().foregroundStyle(ReviewColor.muted)
                }
            }
        }
        .buttonStyle(WorkspaceRowStyle())
        .cueTooltip(summary)
        .accessibilityLabel(label)
        .accessibilityValue(summary)
        .popover(isPresented: $showingDetails, arrowEdge: .bottom) {
            VStack(alignment: .leading, spacing: 12) {
                if fraction == nil {
                    Text("Context unavailable").font(.callout).foregroundStyle(ReviewColor.muted)
                }
                details()
                Button("Show all usage…") { openWindow(id: "consumption") }
            }.padding(16).frame(width: 300).foregroundStyle(ReviewColor.text).background(ReviewColor.panel)
            .cueTooltips()
        }
    }
}
