import SwiftUI

struct TablerIcon: View {
    let name: String
    @ScaledMetric private var size: CGFloat

    init(_ name: String, size: CGFloat = 16) {
        self.name = name
        _size = ScaledMetric(wrappedValue: size, relativeTo: .body)
    }

    var body: some View {
        Image(decorative: "tabler-\(name)")
            .renderingMode(.template)
            .resizable()
            .scaledToFit()
            .frame(width: size, height: size)
    }
}

extension Label where Title == Text, Icon == TablerIcon {
    @MainActor init(_ title: String, tabler name: String, size: CGFloat = 16) {
        self.init {
            Text(title)
        } icon: {
            TablerIcon(name, size: size)
        }
    }
}
