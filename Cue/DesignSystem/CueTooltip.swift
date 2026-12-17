import SwiftUI

extension View {
    func cueTooltip(_ text: String) -> some View {
        modifier(CueTooltipSource(text: text))
    }

    /// Install once per window, sheet or popover, outside scrolling and clipped content.
    func cueTooltips() -> some View {
        overlayPreferenceValue(CueTooltipKey.self) { tooltip in
            CueTooltipOverlay(tooltip: tooltip)
        }
    }
}

private struct CueTooltip {
    let text: String
    let bounds: Anchor<CGRect>
}

private struct CueTooltipKey: PreferenceKey {
    static var defaultValue: CueTooltip? { nil }

    static func reduce(value: inout CueTooltip?, nextValue: () -> CueTooltip?) {
        if let next = nextValue() { value = next }
    }
}

private struct CueTooltipSource: ViewModifier {
    let text: String
    @Environment(\.controlActiveState) private var activeState
    @State private var hovering = false

    func body(content: Content) -> some View {
        content
            .accessibilityHint(text)
            .onHover { hovering = $0 }
            .onChange(of: text) { hovering = false }
            .onChange(of: activeState) { hovering = false }
            .transformAnchorPreference(key: CueTooltipKey.self, value: .bounds) { tooltip, bounds in
                // A button inside a row takes precedence over the row's own help.
                guard hovering, !text.isEmpty, tooltip == nil else { return }
                tooltip = CueTooltip(text: text, bounds: bounds)
            }
    }
}

private struct CueTooltipOverlay: View {
    private struct Target: Equatable {
        let text: String
        let source: CGRect
    }

    let tooltip: CueTooltip?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var ready = false
    @State private var displayed: Target?

    var body: some View {
        GeometryReader { geometry in
            let target = tooltip.flatMap { tooltip -> Target? in
                let source = geometry[tooltip.bounds]
                guard source.intersects(CGRect(origin: .zero, size: geometry.size)) else { return nil }
                return Target(text: tooltip.text, source: source)
            }
            ZStack(alignment: .topLeading) {
                Color.clear
                if let displayed {
                    label(displayed.text, for: displayed.source, in: geometry.size)
                        .transition(.opacity)
                }
            }
            .task(id: target) { await update(target) }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private func update(_ target: Target?) async {
        if let target {
            let motion: Animation?
            if !ready {
                do { try await Task.sleep(for: .milliseconds(180)) } catch { return }
                motion = CueMotion.feedback
            } else if let displayed, displayed.source.insetBy(dx: -32, dy: -32).intersects(target.source) {
                // Move between neighbors without sliding across unrelated parts of the window.
                motion = .timingCurve(0.35, 0, 0.12, 1, duration: 0.14)
            } else {
                motion = nil
            }
            ready = true
            withAnimation(reduceMotion ? nil : motion) { displayed = target }
        } else if ready {
            // Bridge small gaps without starting the dismissal between neighboring controls.
            if !reduceMotion {
                do { try await Task.sleep(for: .milliseconds(50)) } catch { return }
            }
            withAnimation(reduceMotion ? nil : CueMotion.dismiss) { displayed = nil }
            do { try await Task.sleep(for: .milliseconds(reduceMotion ? 300 : 250)) } catch { return }
            ready = false
        }
    }

    private func label(_ text: String, for source: CGRect, in size: CGSize) -> some View {
        let margin: CGFloat = 8
        let gap: CGFloat = 4
        let shape = RoundedRectangle(cornerRadius: 7)
        return Color.clear
            .frame(width: max(0, min(360, size.width - 2 * margin)), height: max(0, size.height - 2 * margin))
            .overlay(alignment: .topLeading) {
                // Crossfade on the same curve, with a quick midpoint to limit overlapping glyphs.
                ZStack {
                    Text(verbatim: text)
                        .font(.callout).lineLimit(8)
                        .foregroundStyle(ReviewColor.text)
                        .id(text)
                        .transition(reduceMotion ? .identity : .opacity.animation(
                            .timingCurve(0.7, 0, 0.3, 1, duration: 0.08)
                        ))
                }
                .padding(.horizontal, 9).padding(.vertical, 5)
                .background(ReviewColor.panel, in: shape)
                .clipShape(shape)
                .overlay { shape.strokeBorder(ReviewColor.border) }
                .shadow(color: .black.opacity(0.14), radius: 5, y: 2)
                .alignmentGuide(.leading) { label in
                    -max(margin, min(source.midX - label.width / 2, size.width - label.width - margin))
                }
                .alignmentGuide(.top) { label in
                    let below = source.maxY + gap
                    let above = source.minY - gap - label.height
                    return below + label.height <= size.height - margin ? -below : -max(margin, above)
                }
            }
    }
}
