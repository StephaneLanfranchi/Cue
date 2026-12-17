import AppKit
import SwiftUI

struct TranscriptCopyButton: View {
    let title: String
    let text: String
    var didCopy: (() -> Void)? = nil
    @State private var confirmation = 0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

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
                Label(String(localized: "Copied"), tabler: "check", size: 14)
                    .foregroundStyle(ReviewColor.green).opacity(confirmation == 0 ? 0 : 1)
            }
            .animation(reduceMotion ? nil : CueMotion.status, value: confirmation != 0)
            .padding(.horizontal, 4).frame(minHeight: 23, alignment: .leading)
        }
        .buttonStyle(WorkspaceRowStyle()).font(.callout).foregroundStyle(ReviewColor.muted)
        .disabled(text.isEmpty)
        .accessibilityLabel(confirmation == 0 ? title : String(localized: "Copied"))
        .cueTooltip(title)
        .task(id: confirmation) {
            guard confirmation != 0 else { return }
            do { try await Task.sleep(for: .seconds(1.5)) } catch { return }
            confirmation = 0
        }
    }
}

extension EnvironmentValues {
    @Entry var messageSkills: [Agent: String] = [:]
    @Entry var messageRecipients: [Agent] = []
}

struct TranscriptText: NSViewRepresentable {
    enum Style: Equatable {
        case message, heading, subheading, finding, findingTitle, code, sourceLine, cell(header: Bool)

        var font: NSFont {
            switch self {
            case .message: return CueTypography.message
            case .heading: return CueTypography.heading
            case .subheading: return NSFontManager.shared.convert(.preferredFont(forTextStyle: .title3), toHaveTrait: .boldFontMask)
            case .finding: return .systemFont(ofSize: 15)
            case .findingTitle: return .systemFont(ofSize: 24, weight: .semibold)
            case .code: return .monospacedSystemFont(ofSize: NSFont.systemFontSize, weight: .regular)
            case .sourceLine: return .monospacedSystemFont(ofSize: 12, weight: .regular)
            case .cell(let header): return .systemFont(ofSize: NSFont.preferredFont(forTextStyle: .callout).pointSize, weight: header ? .bold : .regular)
            }
        }

        var isCode: Bool { self == .code || self == .sourceLine }
    }

    let text: String
    let style: Style
    let accessibilityName: String
    @Environment(\.messageSkills) private var messageSkills
    @Environment(\.messageRecipients) private var messageRecipients

    init(_ text: String, style: Style, accessibilityName: String) {
        self.text = text
        self.style = style
        self.accessibilityName = accessibilityName
    }

    func makeNSView(context: Context) -> TranscriptReadingView {
        let view = TranscriptReadingView()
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

    func updateNSView(_ view: TranscriptReadingView, context: Context) {
        view.setAccessibilityLabel(accessibilityName)
        if view.original != text || view.style != style || view.recipients != messageRecipients || view.skills != messageSkills {
            view.skills = messageSkills
            view.recipients = messageRecipients
            view.clearAccessory()
            view.original = text
            view.style = style
            let attributed = formatted()
            view.textStorage?.setAttributedString(attributed)
            view.unwrappedWidth = max(1, ceil(attributed.size().width))
            view.setSelectedRange(NSRange(location: 0, length: 0))
        }
    }

    private func formatted() -> NSAttributedString {
        let paragraph = NSMutableParagraphStyle()
        switch style {
        case .message, .finding: paragraph.lineSpacing = 5
        case .code: paragraph.lineSpacing = 3
        default: break
        }
        let color: NSColor = switch style {
        case .sourceLine, .code: NSColor(ReviewColor.codeInk)
        case .message, .heading, .subheading: NSColor(ReviewColor.text)
        case .finding: NSColor(ReviewColor.body)
        case .findingTitle: NSColor(ReviewColor.text)
        default: .labelColor
        }
        let baseFont = style.font
        let base: [NSAttributedString.Key: Any] = [.font: baseFont, .foregroundColor: color, .paragraphStyle: paragraph]
        guard !style.isCode, style != .findingTitle,
              let parsed = try? AttributedString(markdown: text, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))
        else { return NSAttributedString(string: text, attributes: base) }
        let result = NSMutableAttributedString()
        for run in parsed.runs {
            var attributes = base
            let intent = run.inlinePresentationIntent ?? []
            var font = intent.contains(.code) ? NSFont.monospacedSystemFont(ofSize: baseFont.pointSize, weight: .regular) : baseFont
            if intent.contains(.stronglyEmphasized) { font = NSFontManager.shared.convert(font, toHaveTrait: .boldFontMask) }
            if intent.contains(.emphasized) { font = NSFontManager.shared.convert(font, toHaveTrait: .italicFontMask) }
            attributes[.font] = font
            if intent.contains(.strikethrough) { attributes[.strikethroughStyle] = NSUnderlineStyle.single.rawValue }
            if let link = run.link { attributes[.link] = link }
            let piece = NSMutableAttributedString(string: String(parsed[run.range].characters), attributes: attributes)
            if !intent.contains(.code), run.link == nil, !messageRecipients.isEmpty {
                AgentCartoucheLayout.style(piece, allowed: messageRecipients, skills: messageSkills, font: font)
            }
            result.append(piece)
        }
        return result
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: TranscriptReadingView, context: Context) -> CGSize? {
        guard let layout = nsView.layoutManager, let container = nsView.textContainer else { return nil }
        let width = min(nsView.unwrappedWidth, max(1, proposal.width ?? nsView.unwrappedWidth))
        // SwiftUI can measure several proposals after placing the view. Keep the displayed line breaks.
        let displayedSize = container.containerSize
        defer { container.containerSize = displayedSize }
        container.containerSize = CGSize(width: width, height: .greatestFiniteMagnitude)
        layout.ensureLayout(for: container)
        let used = layout.usedRect(for: container)
        return CGSize(width: min(width, max(1, ceil(used.width))), height: max(1, ceil(used.height)))
    }
}

final class TranscriptReadingView: NSTextView, NSTextViewDelegate {
    var unwrappedWidth: CGFloat = 1
    var skills: [Agent: String] = [:]
    var recipients: [Agent] = []
    var original: String?
    var style: TranscriptText.Style?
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
        let copy = TranscriptCopyButton(title: String(localized: "Copy"), text: excerpt) { [weak self] in
            self?.clearAccessory()
        }.fixedSize().padding(4).background(ReviewColor.panel)
        let controller = NSHostingController(rootView: copy)
        let popover = NSPopover()
        popover.behavior = .transient
        popover.animates = false
        popover.contentViewController = controller
        popover.contentSize = controller.view.fittingSize
        accessory = popover
        popover.show(relativeTo: rect, of: self, preferredEdge: .maxY)
    }
}
