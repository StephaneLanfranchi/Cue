import SwiftUI

enum WindowHeader {
    static let fallbackHeight: CGFloat = 40
    static let trailingInset: CGFloat = 12
    static let windowControlsWidth: CGFloat = 82
    static let titleBaselineOffset: CGFloat = 1

    static var dragArea: some View {
        Color.clear.frame(minWidth: 0, maxWidth: .infinity)
            .contentShape(Rectangle()).gesture(WindowDragGesture())
            .layoutPriority(-1)
            .accessibilityHidden(true)
    }
}

struct WindowPanelButton: View {
    static let width: CGFloat = 29

    let title: String
    let icon: String
    let isOpen: Bool
    let help: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            TablerIcon(icon, size: 18)
                .frame(width: Self.width, height: 27)
                .contentShape(Rectangle())
        }
        .buttonStyle(WorkspaceRowStyle()).foregroundStyle(ReviewColor.muted)
        .accessibilityLabel(title)
        .accessibilityValue(isOpen ? String(localized: "Open") : String(localized: "Closed"))
        .cueTooltip(help)
    }
}
