import SwiftUI

/// Durations shared by the conversation, navigation and supporting panels.
enum CueMotion {
    static let dismiss = Animation.easeOut(duration: 0.10)
    static let feedback = Animation.easeOut(duration: 0.12)
    static let status = Animation.easeOut(duration: 0.14)
    static let reveal = Animation.easeOut(duration: 0.16)
    static let panel = Animation.easeOut(duration: 0.18)
}

/// Capture eligibility once per view identity. Scrolling or refreshing must never hide an existing row.
struct CueEntrance: ViewModifier {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var entering: Bool
    let rise: CGFloat
    let motion: Animation

    init(enabled: Bool, rise: CGFloat = 0, motion: Animation = CueMotion.reveal) {
        _entering = State(initialValue: enabled)
        self.rise = rise
        self.motion = motion
    }

    func body(content: Content) -> some View {
        let hidden = entering && !reduceMotion
        content
            .opacity(hidden ? 0 : 1)
            .offset(y: hidden ? rise : 0)
            .onAppear {
                guard entering else { return }
                withAnimation(reduceMotion ? nil : motion) { entering = false }
            }
    }
}

enum CueMetrics {
    static let rowRadius: CGFloat = 5
    static let panelRadius: CGFloat = 12
    static let rowSpacing: CGFloat = 8
    static let panelInset: CGFloat = 16
}

enum CueTypography {
    static var heading: NSFont {
        NSFontManager.shared.convert(.preferredFont(forTextStyle: .title2), toHaveTrait: .boldFontMask)
    }

    static var message: NSFont {
        let base = NSFont.preferredFont(forTextStyle: .title3)
        return base.fontDescriptor.withDesign(.rounded).flatMap { NSFont(descriptor: $0, size: base.pointSize) } ?? base
    }
}

enum ReviewColor {
    // Surface and ink pairs from the Parcours prototype, with a matching light appearance.
    static let panel = adaptive(0x232321, 0xFAF9F6)
    static let list = adaptive(0x1E1E1C, 0xF2F1ED)
    static let hover = Color.primary.opacity(0.06)
    static let selected = adaptive(0x36342E, 0xE5E1D6)
    static let border = adaptive(0x45443E, 0xD5D1C8)
    static let composerEdge = adaptive(0x77766F, 0x908D85)
    static let text = adaptive(0xF0EFE9, 0x24231F)
    static let body = adaptive(0xD1CEC6, 0x45433D)
    static let muted = adaptive(0xB3B0A7, 0x605D54)
    static let onSaffron = adaptive(0x24231F, 0xFAF9F6)
    static let saffron = adaptive(0xF5CF76, 0x795607)
    static let claudeSeries = adaptive(0xD39C80, 0x8A5035)
    static let codexSeries = adaptive(0x86ABA8, 0x366C68)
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

struct CuePageHeading: View {
    let title: String
    let context: String
    let icon: String
    @ScaledMetric(relativeTo: .largeTitle) private var titleSize = 28

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Label(context, tabler: icon, size: 14).font(.callout).foregroundStyle(ReviewColor.muted)
            Text(title).font(.system(size: titleSize, weight: .semibold)).tracking(-0.7)
                .foregroundStyle(ReviewColor.text).accessibilityAddTraits(.isHeader)
        }
    }
}

extension View {
    func cuePanel() -> some View {
        self.background(ReviewColor.panel)
            .clipShape(RoundedRectangle(cornerRadius: CueMetrics.panelRadius))
            .overlay { RoundedRectangle(cornerRadius: CueMetrics.panelRadius).strokeBorder(ReviewColor.border).allowsHitTesting(false) }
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
        @Environment(\.accessibilityReduceMotion) private var reduceMotion

        func body(content: Content) -> some View {
            content.contentShape(Rectangle())
                .background(hovering && enabled ? ReviewColor.hover : .clear, in: RoundedRectangle(cornerRadius: CueMetrics.rowRadius))
                .opacity(!enabled ? 0.45 : (pressed ? 0.72 : 1))
                .animation(pressed || reduceMotion ? nil : CueMotion.dismiss, value: pressed)
                .onHover { hovering = $0 }
        }
    }
}

struct CueSearchField: View {
    let prompt: String
    @Binding var text: String
    var focus: FocusState<Bool>.Binding

    var body: some View {
        HStack(spacing: 7) {
            TablerIcon("search", size: 15).foregroundStyle(ReviewColor.muted)
            TextField(prompt, text: $text).textFieldStyle(.plain).focused(focus)
            if !text.isEmpty {
                Button {
                    text = ""
                    focus.wrappedValue = true
                } label: { TablerIcon("circle-x", size: 15).frame(width: 24, height: 24) }
                    .buttonStyle(WorkspaceRowStyle()).accessibilityLabel("Clear search").cueTooltip(String(localized: "Clear search"))
            }
        }
        .padding(.leading, 9).padding(.trailing, 4).frame(minHeight: 31)
        .background(Color("DiscussionSurface"), in: RoundedRectangle(cornerRadius: 7))
        .overlay {
            RoundedRectangle(cornerRadius: 7)
                .strokeBorder(focus.wrappedValue ? Color(nsColor: .keyboardFocusIndicatorColor) : ReviewColor.border,
                              lineWidth: focus.wrappedValue ? 2 : 1)
                .allowsHitTesting(false)
        }
    }
}

struct CuePrimaryAction: ButtonStyle {
    @Environment(\.isEnabled) private var enabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.body.weight(.medium))
            .padding(.horizontal, 12).frame(minHeight: 30)
            .foregroundStyle(enabled ? ReviewColor.onSaffron : ReviewColor.muted)
            .background(enabled ? ReviewColor.saffron : ReviewColor.button, in: RoundedRectangle(cornerRadius: 7))
            .opacity(configuration.isPressed ? 0.8 : 1)
            .animation(configuration.isPressed || reduceMotion ? nil : CueMotion.feedback, value: configuration.isPressed)
    }
}
