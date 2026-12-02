import SwiftUI

enum ReviewColor {
    // Surface and ink pairs from the Parcours prototype, with a matching light appearance.
    static let panel = adaptive(0x232321, 0xFAF9F6)
    static let list = adaptive(0x1E1E1C, 0xF2F1ED)
    static let hover = Color.primary.opacity(0.06)
    static let selected = adaptive(0x36342E, 0xE5E1D6)
    static let border = adaptive(0x45443E, 0xD5D1C8)
    static let text = adaptive(0xF0EFE9, 0x24231F)
    static let body = adaptive(0xD1CEC6, 0x45433D)
    static let muted = adaptive(0xB3B0A7, 0x605D54)
    static let onSaffron = adaptive(0x24231F, 0xFAF9F6)
    static let saffron = adaptive(0xF5CF76, 0x795607)
    static let claudeSeries = adaptive(0xD39C80, 0x995B41)
    static let codexSeries = adaptive(0x86ABA8, 0x457976)
    static let gemini = adaptive(0xACBCE2, 0x4B5D87)
    static let green = adaptive(0x9CB7A5, 0x38694A)
    static let button = adaptive(0x302F2A, 0xF0EEE8)
    static let buttonEdge = adaptive(0x555248, 0xADA89A)
    static let code = adaptive(0x191918, 0xEEECE5)
    static let codeInk = adaptive(0xE5D8B8, 0x55452A)
    static let codeEdge = adaptive(0x8E7947, 0x947B40)

    private static func adaptive(_ dark: Int, _ light: Int) -> Color {
        Color(nsColor: NSColor(name: nil) { appearance in
            let rgb = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? dark : light
            return NSColor(srgbRed: CGFloat(rgb >> 16) / 255,
                           green: CGFloat((rgb >> 8) & 255) / 255,
                           blue: CGFloat(rgb & 255) / 255, alpha: 1)
        })
    }

    static var rule: some View { Rectangle().fill(border).frame(height: 1) }
}

extension Agent {
    var chatIcon: String {
        switch self {
        case .claude: "messages"
        case .codex: "terminal-2"
        case .gemini: "layers-intersect"
        case .cursor: "code"
        }
    }

    var chatColor: Color {
        switch self {
        case .claude: ReviewColor.claudeSeries
        case .codex: ReviewColor.codexSeries
        case .gemini: ReviewColor.gemini
        case .cursor: ReviewColor.body
        }
    }
}

struct CuePageHeading: View {
    let title: String
    let context: String
    let icon: String

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Label(context, tabler: icon, size: 14).font(.callout).foregroundStyle(ReviewColor.muted)
            Text(title).font(.system(size: 32, weight: .semibold)).tracking(-1)
                .foregroundStyle(ReviewColor.text).accessibilityAddTraits(.isHeader)
        }
    }
}

extension View {
    func cuePanel() -> some View {
        self.background(ReviewColor.panel)
            .clipShape(RoundedRectangle(cornerRadius: 12))
            .overlay { RoundedRectangle(cornerRadius: 12).strokeBorder(ReviewColor.border).allowsHitTesting(false) }
    }
}

struct WorkspaceRowStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.modifier(Feedback(pressed: configuration.isPressed))
    }

    private struct Feedback: ViewModifier {
        let pressed: Bool
        @State private var hovering = false
        @Environment(\.isEnabled) private var enabled

        func body(content: Content) -> some View {
            content.contentShape(Rectangle())
                .background(hovering && enabled ? ReviewColor.hover : .clear, in: RoundedRectangle(cornerRadius: 6))
                .opacity(!enabled ? 0.45 : (pressed ? 0.72 : 1))
                .onHover { hovering = $0 }
        }
    }
}
