import SwiftUI

enum WindowHeader {
    static let height: CGFloat = 43
    static let windowControlsWidth: CGFloat = 82

    static var dragArea: some View {
        Color.clear.frame(minWidth: 0, maxWidth: .infinity)
            .contentShape(Rectangle()).gesture(WindowDragGesture())
            .layoutPriority(-1)
            .accessibilityHidden(true)
    }
}

struct WindowPanelButton: View {
    let title: String
    let icon: String
    let isOpen: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            TablerIcon(icon, size: 18)
                .frame(width: 29, height: 27)
                .background(isOpen ? ReviewColor.selected : .clear, in: RoundedRectangle(cornerRadius: 6))
                .contentShape(Rectangle())
        }
        .buttonStyle(WorkspaceRowStyle()).foregroundStyle(ReviewColor.muted)
        .accessibilityLabel(title).accessibilityValue(isOpen ? String(localized: "Open") : String(localized: "Closed")).help(title)
    }
}
