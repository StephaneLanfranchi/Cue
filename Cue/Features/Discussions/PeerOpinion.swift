import AppKit
import SwiftUI

struct OpinionSource: Identifiable {
    let id: String
    let label: String
    let text: String
    let recipient: Agent

    func excerpt(_ text: String, code: Bool = false, recipient: Agent? = nil) -> Self {
        Self(id: id, label: code ? String(localized: "Code snippet") : String(localized: "Selected text"), text: text,
             recipient: recipient ?? self.recipient)
    }
}

extension Message {
    var opinionSource: OpinionSource {
        OpinionSource(id: "message-\(id)", label: String(localized: "Message from \(displayAuthor)"), text: body,
                      recipient: Agent(rawValue: author)?.other ?? mode?.primary.other ?? .claude)
    }
}

fileprivate struct OpinionGuide: Decodable, Identifiable {
    let label: String
    let text: String
    var id: String { label }
}

private struct OpinionRecord: Identifiable {
    let id, anchor, agent, question, shared, status: String
    let response: String?
}

@MainActor @Observable final class OpinionThread {
    let project, thread: String
    var preview: OpinionSource?
    fileprivate var records: [OpinionRecord] = []
    fileprivate var sending = Set<String>()
    fileprivate var errors: [String: String] = [:]
    var loadError: String?
    var revision = 0

    init(project: String, thread: String) {
        self.project = project
        self.thread = thread
    }

    private nonisolated static func load(project: String, thread: String) throws -> [OpinionRecord] {
        let url = LocalMail.relay.appending(path: "runtime.sqlite3")
        guard FileManager.default.fileExists(atPath: url.path) else { return [] }
        let db = try ActivityDatabase(file: url)
        var exists = false
        try db.read("SELECT 1 FROM sqlite_master WHERE type='table' AND name='cue_opinions'") { _ in exists = true }
        guard exists else { return [] }
        var result: [OpinionRecord] = []
        try db.read("""
            SELECT id,anchor,agent,question,shared,status,response,owner FROM cue_opinions
            WHERE project=? AND thread=? ORDER BY created,id
            """, [project, thread]) { row in
            guard let id = row.string(0), let anchor = row.string(1), let agent = row.string(2),
                  let question = row.string(3), let shared = row.string(4), var status = row.string(5) else { return }
            if status == "running", let owner = row.number(7).flatMap(Int32.init(exactly:)),
               kill(owner, 0) == -1, errno == ESRCH { status = "interrupted" }
            result.append(.init(id: id, anchor: anchor, agent: agent, question: question, shared: shared,
                                status: status, response: row.string(6)))
        }
        return result
    }

    func observe() async {
        while !Task.isCancelled {
            do {
                let rows = try await Task.detached(priority: .utility) { [project, thread] in
                    try Self.load(project: project, thread: thread)
                }.value
                guard !Task.isCancelled else { return }
                records = rows
                loadError = nil
                if sending.isEmpty && !rows.contains(where: { $0.status == "running" }) { return }
            } catch { loadError = String(localized: "Unable to read opinions.") }
            do { try await Task.sleep(for: .seconds(1)) } catch { return }
        }
    }

    fileprivate func send(_ source: OpinionSource, agent: Agent, model: String, question: String, shared: String) {
        guard sending.insert(source.id).inserted else { return }
        errors[source.id] = nil
        let request = ["id": UUID().uuidString, "project": project, "thread": thread, "anchor": source.id,
                       "agent": agent.rawValue, "question": question, "shared": shared,
                       "model": model]
        revision += 1
        Task {
            do {
                try await Task.detached(priority: .utility) {
                    try runCueWorker("peer_opinion", request: request)
                }.value
            } catch { errors[source.id] = error.localizedDescription }
            sending.remove(source.id)
            revision += 1
        }
    }

}

nonisolated func runCueWorker(_ name: String, request: [String: String]) throws {
    guard let helper = Bundle.main.url(forResource: name, withExtension: "py") else {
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
        if name == "shared_plan", proc.terminationStatus == 1,
           let detail = String(decoding: diagnostic, as: UTF8.self).split(separator: "\n").last {
            throw MailError(String(detail.prefix(400)))
        }
        throw MailError(String(localized: "The request failed. You can try again."))
    }
}

extension EnvironmentValues {
    @Entry var opinionThread: OpinionThread? = nil
}

struct TranscriptCopyButton: View {
    let title: String
    let text: String
    var didCopy: (() -> Void)? = nil
    @State private var confirmation = 0

    var body: some View {
        Button {
            let pasteboard = NSPasteboard.general
            pasteboard.clearContents()
            if pasteboard.setString(text, forType: .string) {
                confirmation += 1
                didCopy?()
            }
        } label: {
            ZStack(alignment: .leading) {
                Label(title, tabler: "copy", size: 14).opacity(confirmation == 0 ? 1 : 0)
                if confirmation != 0 { Label(String(localized: "Copied"), tabler: "check", size: 14) }
            }
                .padding(.horizontal, 4).frame(minHeight: 23, alignment: .leading)
        }
        .buttonStyle(WorkspaceRowStyle()).font(.caption).foregroundStyle(ReviewColor.muted)
        .disabled(text.isEmpty)
        .accessibilityLabel(confirmation == 0 ? title : String(localized: "Copied"))
        .help(title)
        .task(id: confirmation) {
            guard confirmation != 0 else { return }
            do { try await Task.sleep(for: .seconds(1.5)) } catch { return }
            confirmation = 0
        }
    }
}

struct OpinionAction: View {
    let source: OpinionSource
    var showsButton = true
    var copyButton: TranscriptCopyButton? = nil
    @Environment(\.opinionThread) private var thread

    var body: some View {
        if let thread {
            let entries = thread.records.filter { $0.anchor == source.id }
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    copyButton
                    if showsButton {
                        Button {
                            thread.preview = source
                        } label: {
                            Label(String(localized: "Ask for an Opinion"), tabler: "messages", size: 14)
                                .padding(.horizontal, 4).frame(minHeight: 23)
                        }
                        .buttonStyle(WorkspaceRowStyle()).font(.caption).foregroundStyle(ReviewColor.muted)
                        .disabled(source.text.isEmpty || thread.sending.contains(source.id))
                        .help(String(localized: "Review the shared content before sending"))
                    }
                }
                ForEach(entries) { entry in
                    OpinionReply(entry: entry)
                }
                if thread.sending.contains(source.id), entries.last?.status != "running" {
                    Text(String(localized: "Sending request…")).font(.caption).foregroundStyle(ReviewColor.muted)
                }
                if let error = thread.errors[source.id], entries.last?.status != "failed" {
                    Text(error).font(.caption).foregroundStyle(.secondary)
                }
            }
        }
    }
}

private struct OpinionReply: View {
    let entry: OpinionRecord
    @State private var showsContext = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            AgentIdentityLabel(source: entry.agent, title: String(localized: "Opinion from \(entry.agent)")).font(.subheadline.weight(.semibold))
            DisclosureGroup(entry.question, isExpanded: $showsContext) {
                Text(verbatim: entry.shared).font(.callout).textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading).padding(.vertical, 4)
            }.font(.callout).foregroundStyle(ReviewColor.muted)
            if let answer = entry.response {
                if entry.status == "completed" {
                    let source = OpinionSource(id: "opinion-" + entry.id, label: String(localized: "Opinion from \(entry.agent)"),
                                               text: answer, recipient: Agent(rawValue: entry.agent)?.other ?? .claude)
                    MessageBody(source: source)
                    OpinionAction(source: source, showsButton: false,
                                  copyButton: .init(title: String(localized: "Copy Message"), text: answer))
                } else {
                    Text(answer).font(.callout).foregroundStyle(.secondary)
                }
            } else {
                Text(entry.status == "running" ? String(localized: "Waiting for a reply…") : String(localized: "Consultation interrupted."))
                    .font(.callout).foregroundStyle(ReviewColor.muted)
            }
        }
        .padding(.leading, 12).padding(.vertical, 3)
        .overlay(alignment: .leading) { Rectangle().fill(ReviewColor.border).frame(width: 2) }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct OpinionPreview: View {
    let source: OpinionSource
    let thread: OpinionThread
    @Environment(\.dismiss) private var dismiss
    @State private var agent: Agent
    @State private var models = ModelChoices.shared.values
    @State private var automaticTitles: [Agent: String] = [:]
    @State private var question = ""
    @State private var excerpt: String
    @State private var attachments: [String] = []
    @State private var guides: [OpinionGuide] = []
    @State private var expandedGuide: String?
    @State private var loadedFor: Agent?
    @State private var guideLoadError: String?
    @State private var reload = 0
    @State private var error: String?
    @FocusState private var editingQuestion: Bool

    init(source: OpinionSource, thread: OpinionThread) {
        self.source = source
        self.thread = thread
        _agent = State(initialValue: ModelChoices.shared.installed.contains(source.recipient) ? source.recipient : ModelChoices.shared.installed.first(where: Agent.collaborators.contains) ?? .claude)
        _excerpt = State(initialValue: source.text)
    }

    private var shared: String { ([source.label + "\n" + excerpt] + attachments).joined(separator: "\n\n") }
    private var valid: Bool {
        loadedFor == agent && ModelChoices.shared.installed.contains(agent) && !question.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && question.utf8.count <= 8000 &&
        !excerpt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && shared.utf8.count <= 96_000
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Text(String(localized: "Ask for an Opinion")).font(.system(size: 16, weight: .semibold))
                Spacer()
                Button { dismiss() } label: { TablerIcon("x", size: 15).frame(width: 26, height: 26) }
                    .buttonStyle(WorkspaceRowStyle()).foregroundStyle(ReviewColor.muted)
                    .keyboardShortcut(.cancelAction).accessibilityLabel(String(localized: "Close request"))
            }
            TextField(String(localized: "Shared excerpt"), text: $excerpt, axis: .vertical)
                .textFieldStyle(.plain).lineLimit(1...5)
                .font(source.label == String(localized: "Code snippet") ? .body.monospaced() : .body)
                .foregroundStyle(ReviewColor.codeInk)
                .padding(.leading, 12).padding(.vertical, 8)
                .overlay(alignment: .leading) { Rectangle().fill(ReviewColor.border).frame(width: 2) }
                .accessibilityLabel(String(localized: "Shared excerpt, editable"))
            TextField(String(localized: "Ask your question…"), text: $question, axis: .vertical)
                .textFieldStyle(.plain).font(.system(size: 16)).focused($editingQuestion)
                .lineLimit(3...5).frame(minHeight: 74, alignment: .topLeading)
                .accessibilityLabel(String(localized: "Your question"))
            if !attachments.isEmpty {
                ScrollView {
                    VStack(alignment: .leading, spacing: 8) {
                        ForEach(attachments.indices, id: \.self) { i in
                            HStack(alignment: .top) {
                                DisclosureGroup(attachments[i].components(separatedBy: "\n").first ?? String(localized: "File")) {
                                    Text(verbatim: attachments[i].components(separatedBy: "\n").dropFirst().joined(separator: "\n"))
                                        .font(.caption.monospaced()).textSelection(.enabled)
                                }
                                Spacer()
                                Button { attachments.remove(at: i) } label: { TablerIcon("x", size: 14) }
                                    .accessibilityLabel(String(localized: "Remove file")).buttonStyle(.borderless)
                            }
                        }
                    }
                }.frame(maxHeight: 100)
            }
            guideSection
            if shared.utf8.count > 96_000 || question.utf8.count > 8000 {
                Text(String(localized: "Shorten the selection or your question before sending.")).font(.caption).foregroundStyle(.red)
            }
            if let error { Text(error).font(.caption).foregroundStyle(.red) }
            VStack(spacing: 10) {
                Divider()
                HStack(spacing: 7) {
                    CompactModelSelector(agent: agent, availableAgents: ModelChoices.shared.installed.filter(Agent.collaborators.contains),
                                         values: models, automaticTitles: automaticTitles) { recipient, model in
                        models[recipient.rawValue] = model
                        agent = recipient
                    } footer: { _ in EmptyView() }
                    Button(action: attach) { TablerIcon("plus", size: 16).frame(width: 28, height: 28) }
                        .buttonStyle(WorkspaceRowStyle()).accessibilityLabel(String(localized: "Attach a text file"))
                        .help(String(localized: "Attach a text file"))
                    Spacer()
                    Button {
                        thread.send(source, agent: agent, model: models[agent.rawValue] ?? "",
                                    question: question, shared: shared)
                        dismiss()
                    } label: {
                        Text(String(localized: "Send")).fontWeight(.semibold).padding(.horizontal, 12).frame(height: 28)
                            .foregroundStyle(valid ? ReviewColor.onSaffron : ReviewColor.muted)
                            .background(valid ? ReviewColor.saffron : ReviewColor.button, in: RoundedRectangle(cornerRadius: 6))
                    }.buttonStyle(.plain).disabled(!valid).keyboardShortcut(.return, modifiers: .command)
                        .accessibilityLabel(String(localized: "Send to \(agent.rawValue)")).help(String(localized: "Send (⌘↩)"))
                }.font(.callout)
            }
        }.padding(.horizontal, 20).padding(.top, 18).padding(.bottom, 14)
            .frame(width: 520).foregroundStyle(ReviewColor.text).background(ReviewColor.panel)
            .onAppear { editingQuestion = true }
            .task { automaticTitles = await ModelChoices.shared.automaticTitles(in: thread.project) }
            .task(id: "\(agent.rawValue)/\(reload)") { await loadGuides(for: agent) }
    }

    private func loadGuides(for recipient: Agent) async {
        loadedFor = nil
        expandedGuide = nil
        guideLoadError = nil
        do {
            guard let helper = Bundle.main.url(forResource: "peer_opinion", withExtension: "py") else {
                throw MailError(String(localized: "The opinions component could not be found."))
            }
            let result = try await LocalMail.report([OpinionGuide].self, arguments: ["--preview-guides", recipient.rawValue, thread.project], helper: helper)
            try Task.checkCancellation()
            guard recipient == agent else { return }
            guides = result
            loadedFor = recipient
        } catch {
            if !Task.isCancelled, recipient == agent { guideLoadError = String(localized: "Unable to read instructions.") }
        }
    }

    private var guideSection: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(String(localized: "Automatically applied instructions")).font(.callout.weight(.medium))
            if loadedFor == agent {
                if guides.isEmpty {
                    Text(String(localized: "No instruction file for this agent.")).font(.caption).foregroundStyle(ReviewColor.muted)
                } else {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 3) {
                            ForEach(guides) { guide in
                                DisclosureGroup(isExpanded: Binding(get: { expandedGuide == guide.id },
                                    set: { expandedGuide = $0 ? guide.id : nil })) {
                                    Text(verbatim: guide.text)
                                        .font(.caption.monospaced()).foregroundStyle(ReviewColor.body)
                                        .textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                                        .padding(.vertical, 5)
                                } label: {
                                    Text(guide.label)
                                        .font(.callout).lineLimit(2)
                                }.padding(.vertical, 2)
                            }
                        }.frame(maxWidth: .infinity, alignment: .leading)
                    }.scrollBounceBehavior(.basedOnSize)
                        .frame(height: expandedGuide == nil ? min(110, CGFloat(guides.count) * 25) : 156)
                }
            } else if let guideLoadError {
                HStack {
                    Text(guideLoadError).font(.caption)
                    Button(String(localized: "Try Again")) { reload += 1 }.buttonStyle(.link)
                }
            } else {
                Text(String(localized: "Reading instructions…")).font(.caption).foregroundStyle(ReviewColor.muted)
            }
        }
    }

    private func attach() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            let handle = try FileHandle(forReadingFrom: url)
            defer { try? handle.close() }
            let data = try handle.read(upToCount: 96_001) ?? Data()
            guard data.count <= 96_000, !data.contains(0), let content = String(data: data, encoding: .utf8) else {
                throw MailError(String(localized: "Choose a UTF-8 text file smaller than 96 KB."))
            }
            attachments.append(String(localized: "File · \(url.lastPathComponent)") + "\n" + content)
            error = nil
        } catch { self.error = error.localizedDescription }
    }
}

extension EnvironmentValues {
    @Entry var messageRecipients: [Agent] = []
}

// Keep the reading surface and the range used for sharing in the same text view.
struct OpinionText: NSViewRepresentable {
    enum Style: Equatable {
        case message, heading, finding, findingTitle, code, sourceLine, cell(header: Bool)

        var font: NSFont {
            switch self {
            case .message:
                let base = NSFont.preferredFont(forTextStyle: .title3)
                return base.fontDescriptor.withDesign(.rounded).flatMap { NSFont(descriptor: $0, size: base.pointSize) } ?? base
            case .heading: return .preferredFont(forTextStyle: .headline)
            case .finding: return .systemFont(ofSize: 15)
            case .findingTitle: return .systemFont(ofSize: 24, weight: .semibold)
            case .code: return .monospacedSystemFont(ofSize: NSFont.systemFontSize, weight: .regular)
            case .sourceLine: return .monospacedSystemFont(ofSize: 12, weight: .regular)
            case .cell(let header): return .systemFont(ofSize: NSFont.smallSystemFontSize, weight: header ? .bold : .regular)
            }
        }

        var isCode: Bool { self == .code || self == .sourceLine }
    }

    let text: String
    let style: Style
    let source: OpinionSource
    var selection: Binding<String>?
    let accessibilityName: String?
    @Environment(\.messageRecipients) private var messageRecipients
    @Environment(\.opinionThread) private var thread

    init(_ text: String, style: Style, source: OpinionSource, selection: Binding<String>? = nil, accessibilityName: String? = nil) {
        self.text = text
        self.style = style
        self.source = source
        self.selection = selection
        self.accessibilityName = accessibilityName
    }

    func makeNSView(context: Context) -> OpinionReadingView {
        let view = OpinionReadingView()
        AgentCartoucheLayout.install(in: view)
        view.isEditable = false
        view.isSelectable = true
        view.drawsBackground = false
        view.isVerticallyResizable = false
        view.isHorizontallyResizable = false
        view.textContainerInset = .zero
        view.textContainer?.lineFragmentPadding = 0
        view.textContainer?.widthTracksTextView = true
        view.delegate = view
        return view
    }

    func updateNSView(_ view: OpinionReadingView, context: Context) {
        view.onAsk = { [weak thread] excerpt, recipient in
            thread?.preview = source.excerpt(excerpt, code: style.isCode, recipient: recipient)
        }
        view.onSelect = { selection?.wrappedValue = $0 }
        if view.original != text || view.style != style || view.anchor != source.id || view.recipients != messageRecipients {
            view.recipients = messageRecipients
            view.clearAccessory()
            view.original = text
            view.style = style
            view.anchor = source.id
            view.setAccessibilityLabel(accessibilityName ?? (style.isCode ? String(localized: "Code snippet") : source.label))
            view.textStorage?.setAttributedString(formatted())
            view.setSelectedRange(NSRange(location: 0, length: 0))
        }
    }

    private func formatted() -> NSAttributedString {
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = style == .message || style == .finding ? 5 : 0
        let color: NSColor = switch style {
        case .sourceLine: NSColor(ReviewColor.codeInk)
        case .finding: NSColor(ReviewColor.body)
        case .findingTitle: NSColor(ReviewColor.text)
        default: .labelColor
        }
        let base: [NSAttributedString.Key: Any] = [.font: style.font, .foregroundColor: color, .paragraphStyle: paragraph]
        guard !style.isCode, style != .findingTitle,
              let parsed = try? AttributedString(markdown: text, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))
        else { return NSAttributedString(string: text, attributes: base) }
        let result = NSMutableAttributedString()
        for run in parsed.runs {
            var attributes = base
            let intent = run.inlinePresentationIntent ?? []
            var font = intent.contains(.code) ? NSFont.monospacedSystemFont(ofSize: style.font.pointSize, weight: .regular) : style.font
            if intent.contains(.stronglyEmphasized) { font = NSFontManager.shared.convert(font, toHaveTrait: .boldFontMask) }
            if intent.contains(.emphasized) { font = NSFontManager.shared.convert(font, toHaveTrait: .italicFontMask) }
            attributes[.font] = font
            if intent.contains(.strikethrough) { attributes[.strikethroughStyle] = NSUnderlineStyle.single.rawValue }
            if let link = run.link { attributes[.link] = link }
            let piece = NSMutableAttributedString(string: String(parsed[run.range].characters), attributes: attributes)
            if !intent.contains(.code), run.link == nil, !messageRecipients.isEmpty {
                AgentCartoucheLayout.style(piece, allowed: messageRecipients, font: font)
            }
            result.append(piece)
        }
        return result
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: OpinionReadingView, context: Context) -> CGSize? {
        guard let layout = nsView.layoutManager, let container = nsView.textContainer else { return nil }
        let width: CGFloat
        if let proposed = proposal.width, proposed.isFinite { width = max(1, proposed) }
        else { width = max(1, ceil(nsView.attributedString().size().width)) }
        container.containerSize = CGSize(width: width, height: .greatestFiniteMagnitude)
        layout.ensureLayout(for: container)
        let used = layout.usedRect(for: container)
        return CGSize(width: min(width, max(1, ceil(used.width))), height: max(1, ceil(used.height)))
    }
}

private struct SelectionOpinionPicker: View {
    let excerpt: String
    let close: () -> Void
    let choose: (Agent) -> Void

    var body: some View {
        HStack(spacing: 2) {
            TranscriptCopyButton(title: String(localized: "Copy"), text: excerpt, didCopy: close)
            Divider().frame(height: 15)
            Text(String(localized: "Ask"))
                .font(.caption).foregroundStyle(ReviewColor.muted)
                .padding(.leading, 6).padding(.trailing, 3)
            ForEach(ModelChoices.shared.installed.filter(Agent.collaborators.contains)) { agent in
                Button { choose(agent) } label: {
                    HStack(spacing: 5) {
                        AgentIcon(agent, size: 15)
                        Text(agent.rawValue).font(.callout.weight(.medium))
                    }.padding(.horizontal, 7).frame(minHeight: 28)
                }.buttonStyle(WorkspaceRowStyle()).foregroundStyle(ReviewColor.text)
                    .accessibilityLabel(String(localized: "Ask \(agent.rawValue) about the selection"))
            }
        }.fixedSize().padding(4).background(ReviewColor.panel)
    }
}

final class OpinionReadingView: NSTextView, NSTextViewDelegate {
    var recipients: [Agent] = []
    var original: String?
    var anchor: String?
    var style: OpinionText.Style?
    var onAsk: ((String, Agent) -> Void)?
    var onSelect: ((String) -> Void)?
    private var accessory: NSPopover?

    private var excerpt: String? {
        let range = selectedRange()
        let content = string as NSString
        guard range.length > 0, range.location != NSNotFound, NSMaxRange(range) <= content.length else { return nil }
        let value = content.substring(with: range)
        return value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : value
    }

    func textViewDidChangeSelection(_ notification: Notification) {
        clearAccessory()
        onSelect?(excerpt ?? "")
        // Default run loop mode resumes after the native drag has finished tracking.
        if excerpt != nil { perform(#selector(showAccessory), with: nil, afterDelay: 0, inModes: [.default]) }
    }

    func clearAccessory() {
        NSObject.cancelPreviousPerformRequests(withTarget: self, selector: #selector(showAccessory), object: nil)
        accessory?.close()
        accessory = nil
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if newWindow == nil { clearAccessory() }
        super.viewWillMove(toWindow: newWindow)
    }

    @objc private func showAccessory() {
        guard let excerpt, window != nil, let layout = layoutManager, let container = textContainer else { return }
        let glyphs = layout.glyphRange(forCharacterRange: selectedRange(), actualCharacterRange: nil)
        guard glyphs.length > 0 else { return }
        var line = NSRange()
        _ = layout.lineFragmentRect(forGlyphAt: glyphs.location, effectiveRange: &line)
        let bounds = layout.boundingRect(forGlyphRange: NSIntersectionRange(glyphs, line), in: container)
        let rect = bounds.offsetBy(dx: textContainerOrigin.x, dy: textContainerOrigin.y)
        if !visibleRect.intersects(rect) { scrollToVisible(rect) }
        guard !rect.isEmpty else { return }
        let picker = SelectionOpinionPicker(excerpt: excerpt, close: { [weak self] in self?.clearAccessory() }) { [weak self] agent in
            self?.clearAccessory()
            self?.onAsk?(excerpt, agent)
        }
        let controller = NSHostingController(rootView: picker)
        let popover = NSPopover()
        popover.behavior = .transient
        popover.animates = false
        popover.contentViewController = controller
        popover.contentSize = controller.view.fittingSize
        accessory = popover
        popover.show(relativeTo: rect, of: self, preferredEdge: .maxY)
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        clearAccessory()
        let menu = super.menu(for: event)
        if let menu, let excerpt {
            menu.insertItem(.separator(), at: 0)
            for (index, agent) in ModelChoices.shared.installed.filter(Agent.collaborators.contains).enumerated() {
                let item = NSMenuItem(title: String(localized: "Ask \(agent.rawValue)"), action: #selector(ask(_:)), keyEquivalent: "")
                item.target = self
                item.image = agent.menuIcon
                item.representedObject = Request(text: excerpt, recipient: agent)
                menu.insertItem(item, at: index)
            }
        }
        return menu
    }

    private struct Request {
        let text: String
        let recipient: Agent
    }

    @objc private func ask(_ sender: NSMenuItem) {
        guard let request = sender.representedObject as? Request else { return }
        clearAccessory()
        onAsk?(request.text, request.recipient)
    }
}
