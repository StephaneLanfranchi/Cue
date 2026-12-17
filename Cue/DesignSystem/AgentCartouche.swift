import SwiftUI

extension Agent {
    var chatImage: NSImage? { NSImage(named: "tabler-" + chatIcon) }

    var menuIcon: NSImage? {
        guard let icon = chatImage?.copy() as? NSImage else { return nil }
        icon.size = NSSize(width: 16, height: 16)
        return icon
    }
}

struct AgentIcon: View {
    let agent: Agent
    let size: CGFloat

    init(_ agent: Agent, size: CGFloat) {
        self.agent = agent
        self.size = size
    }

    var body: some View {
        TablerIcon(agent.chatIcon, size: size)
            .foregroundStyle(agent.chatColor)
            .accessibilityHidden(true)
    }
}

struct AgentMark: View {
    let agent: Agent

    var body: some View {
        AgentIcon(agent, size: 18)
            .padding(7)
            .background(agent.chatColor.opacity(0.11), in: RoundedRectangle(cornerRadius: 8))
    }
}

/// Uses the catalog's own source names, including entries from other editors.
struct AgentIdentityLabel: View {
    private let agent: Agent?
    private let title: String
    private let size: CGFloat

    init(_ agent: Agent, title: String? = nil, size: CGFloat = 14) {
        self.agent = agent
        self.title = title ?? agent.rawValue
        self.size = size
    }

    init(source: String, title: String? = nil, size: CGFloat = 14) {
        self.agent = Agent(displayName: source)
        self.title = title ?? source
        self.size = size
    }

    var body: some View {
        if let agent {
            Label { Text(verbatim: title) } icon: { AgentIcon(agent, size: size) }
                .labelStyle(.titleAndIcon)
        } else {
            Text(verbatim: title)
        }
    }
}

/// Draw the compartment over the address prefix. TextKit retains the original
/// characters for editing, undo, copying, accessibility and recipient routing.
final class AgentCartoucheLayout: NSLayoutManager {
    static let agentKey = NSAttributedString.Key("CueAddressAgent")

    private static let skillKey = NSAttributedString.Key("CueSkillAgent")

    @MainActor static func install(in view: NSTextView) {
        guard let container = view.textContainer else { return }
        container.replaceLayoutManager(AgentCartoucheLayout())
    }

    static func style(_ text: NSMutableAttributedString, allowed: [Agent], skills: [Agent: String] = [:],
                      addressOffsets: Set<Int>? = nil, font: NSFont) {
        let label = NSFont.systemFont(ofSize: font.pointSize * 0.86, weight: .semibold)
        for token in ComposerToken.tokens(in: text.string) {
            if token.trigger == "/", !skills.isEmpty {
                let owners = ComposerToken.recipients(before: token, in: text.string, fallback: allowed)
                if let agent = owners.first(where: { skills[$0].map(token.matchesSkill) == true }), let name = skills[agent] {
                    let range = NSRange(location: NSRange(token.range, in: text.string).location, length: 1 + name.utf16.count)
                    let type = NSFont.monospacedSystemFont(ofSize: font.pointSize * 0.94, weight: .semibold)
                    text.addAttributes([skillKey: agent.rawValue, .font: type, .foregroundColor: NSColor(agent.chatColor)], range: range)
                }
                continue
            }
            guard let agent = token.mentionedAgent, allowed.contains(agent) else { continue }
            let start = NSRange(token.range, in: text.string).location
            if let addressOffsets, !addressOffsets.contains(start) { continue }
            let length = agent.mention.utf16.count + 1
            text.addAttributes([agentKey: agent.rawValue, .font: label, .foregroundColor: NSColor(agent.chatColor)],
                               range: NSRange(location: start, length: length))
            let prefixWidth = ("@" as NSString).size(withAttributes: [.font: label]).width
            text.addAttributes([.foregroundColor: NSColor.clear, .kern: label.pointSize * 1.90 - prefixWidth],
                               range: NSRange(location: start, length: 1))
            text.addAttribute(.kern, value: label.pointSize * 0.36, range: NSRange(location: start + length - 1, length: 1))
        }
    }

    override func drawBackground(forGlyphRange glyphs: NSRange, at origin: NSPoint) {
        if let storage = textStorage, let container = textContainers.first {
            let chars = characterRange(forGlyphRange: glyphs, actualGlyphRange: nil)
            storage.enumerateAttribute(Self.skillKey, in: chars) { value, run, _ in
                guard let name = value as? String, let agent = Agent(rawValue: name) else { return }
                let range = glyphRange(forCharacterRange: run, actualCharacterRange: nil)
                enumerateLineFragments(forGlyphRange: range) { _, _, _, line, _ in
                    let part = NSIntersectionRange(line, range)
                    let box = self.boundingRect(forGlyphRange: part, in: container)
                        .offsetBy(dx: origin.x, dy: origin.y).insetBy(dx: -1, dy: 0.5)
                    let path = NSBezierPath(roundedRect: box, xRadius: 4, yRadius: 4)
                    let color = NSColor(agent.chatColor)
                    color.withAlphaComponent(0.13).setFill()
                    path.fill()
                    color.withAlphaComponent(0.38).setStroke()
                    path.stroke()
                }
            }
            storage.enumerateAttribute(Self.agentKey, in: chars) { value, run, _ in
                guard let name = value as? String, let agent = Agent(rawValue: name),
                      let font = storage.attribute(.font, at: run.location, effectiveRange: nil) as? NSFont else { return }
                // A dirty rect may only contain the end of an address.
                var whole = NSRange()
                _ = storage.attribute(Self.agentKey, at: run.location, longestEffectiveRange: &whole,
                                      in: NSRange(location: 0, length: storage.length))
                let range = glyphRange(forCharacterRange: whole, actualCharacterRange: nil)
                var box = boundingRect(forGlyphRange: range, in: container).offsetBy(dx: origin.x, dy: origin.y)
                let height = ceil(font.pointSize * 1.40)
                box = CGRect(x: box.minX, y: (box.midY - height / 2).rounded(), width: box.width, height: height)
                let color = NSColor(agent.chatColor)
                let outline = NSBezierPath(roundedRect: box.insetBy(dx: 0.5, dy: 0.5), xRadius: 4, yRadius: 4)
                let pane = CGRect(x: box.minX, y: box.minY, width: font.pointSize * 1.55, height: box.height)
                NSGraphicsContext.saveGraphicsState()
                outline.addClip()
                color.withAlphaComponent(0.12).setFill()
                pane.fill()
                color.withAlphaComponent(0.18).setFill()
                CGRect(x: pane.maxX - 1, y: pane.minY, width: 1, height: height).fill()
                NSGraphicsContext.restoreGraphicsState()
                color.withAlphaComponent(0.28).setStroke()
                outline.stroke()
                if let image = agent.chatImage, let context = NSGraphicsContext.current?.cgContext {
                    let side = font.pointSize
                    let rect = CGRect(x: pane.midX - side / 2, y: pane.midY - side / 2, width: side, height: side)
                    context.beginTransparencyLayer(in: rect, auxiliaryInfo: nil)
                    image.draw(in: rect)
                    color.setFill()
                    rect.fill(using: .sourceIn)
                    context.endTransparencyLayer()
                }
            }
        }
        super.drawBackground(forGlyphRange: glyphs, at: origin)
    }
}
