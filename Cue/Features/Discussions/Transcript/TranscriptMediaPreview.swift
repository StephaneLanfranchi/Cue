import SwiftUI

struct TranscriptMediaPreview: View {
    let media: TranscriptMedia
    let directory: String?
    var sourceLabel = String(localized: "SVG source")
    var onDiagramUnavailable: (() -> Void)?
    var showSource: (() -> Void)?
    @Environment(\.colorScheme) private var colorScheme
    @State private var hovering = false
    @FocusState private var focused: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var thumbnail: CGImage?
    @State private var loading = true
    @State private var expanded = false

    var body: some View {
        Group {
            if let thumbnail {
                let size = inlineSize(for: thumbnail)
                let shape = RoundedRectangle(cornerRadius: 8, style: .continuous)
                Button { expanded = true } label: {
                    Image(decorative: thumbnail, scale: 1)
                        .resizable().interpolation(.high).scaledToFit()
                        .frame(maxWidth: size.width, maxHeight: size.height)
                        .clipShape(shape)
                        .overlay { shape.strokeBorder(.primary.opacity(0.10), lineWidth: 0.5) }
                        .overlay(alignment: .bottomTrailing) {
                            if hovering || focused {
                                TablerIcon("arrows-maximize", size: 13)
                                    .foregroundStyle(ReviewColor.text).padding(6)
                                    .background(ReviewColor.panel, in: RoundedRectangle(cornerRadius: 5))
                                    .padding(6).transition(.opacity)
                                    .accessibilityHidden(true).allowsHitTesting(false)
                            }
                        }
                        .contentShape(shape)
                }
                .buttonStyle(.plain)
                .focused($focused)
                .onHover { hovering = $0 }
                .animation(reduceMotion ? nil : CueMotion.feedback, value: hovering)
                .accessibilityLabel(String(localized: "Enlarge \(media.label)"))
                .cueTooltip(String(localized: "Enlarge"))
                .contextMenu {
                    Button(String(localized: "Enlarge")) { expanded = true }
                    if let showSource { Button(sourceLabel, action: showSource) }
                }
                .sheet(isPresented: $expanded) {
                    EnlargedMedia(media: media, directory: directory, thumbnail: thumbnail, sourceLabel: sourceLabel, showSource: showSource)
                }
            } else if loading {
                ProgressView().controlSize(.small).frame(height: 84)
                    .accessibilityLabel(String(localized: "Loading preview"))
            } else {
                VStack(alignment: .leading, spacing: 4) {
                    Text(String(localized: "\(media.label) · Preview unavailable"))
                    if let showSource { Button(sourceLabel, action: showSource).buttonStyle(.link) }
                }
                .font(.callout).foregroundStyle(ReviewColor.muted)
            }
        }
        .task(id: media) {
            loading = true
            thumbnail = nil
            let result = await media.preview(in: directory, maxPixelSize: 900, dark: colorScheme == .dark)
            guard !Task.isCancelled else { return }
            thumbnail = result
            loading = false
            if result == nil, media.language != nil { onDiagramUnavailable?() }
        }
        .id(directory)
        .id(media.language != nil && colorScheme == .dark)
    }
    // Reserve more reading space for a diagram's labels while keeping portrait images compact.
    private func inlineSize(for bitmap: CGImage) -> CGSize {
        let bounds: CGSize
        switch media {
        case .diagram, .rendered: bounds = CGSize(width: 336, height: 184)
        case .image: bounds = CGSize(width: 256, height: 148)
        }
        let width = CGFloat(bitmap.width), height = CGFloat(bitmap.height)
        let scale = min(1, bounds.width / width, bounds.height / height)
        return CGSize(width: width * scale, height: height * scale)
    }

}

private struct EnlargedMedia: View {
    let media: TranscriptMedia
    let directory: String?
    let thumbnail: CGImage
    let sourceLabel: String
    let showSource: (() -> Void)?
    @Environment(\.dismiss) private var dismiss
    @State private var image: CGImage?

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Text(media.label).font(.headline).lineLimit(2)
                Spacer(minLength: 4)
                if let showSource {
                    Button {
                        dismiss()
                        showSource()
                    } label: {
                        Label(sourceLabel, tabler: "code", size: 15)
                            .font(.callout).padding(.horizontal, 6).frame(minHeight: 30)
                    }
                    .buttonStyle(WorkspaceRowStyle()).cueTooltip(sourceLabel)
                }
                Button { dismiss() } label: {
                    TablerIcon("x", size: 16).frame(width: 30, height: 30)
                }
                .buttonStyle(WorkspaceRowStyle()).keyboardShortcut(.cancelAction)
                .accessibilityLabel(String(localized: "Close Preview")).cueTooltip(String(localized: "Close (Esc)"))
            }
            .padding(.horizontal, 16).padding(.vertical, 8)
            ReviewColor.rule
            Image(decorative: image ?? thumbnail, scale: 1)
                .resizable().scaledToFit().padding(16)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .accessibilityElement(children: .ignore).accessibilityLabel(media.label)
                .accessibilityAddTraits(.isImage)
        }
        .foregroundStyle(ReviewColor.text).background(ReviewColor.panel)
        .cueTooltips()
        .presentationSizing(.page)
        .task(id: media) {
            guard media.language == nil else { return } // The inline bitmap already holds the full rendering.
            let result = await media.preview(in: directory, maxPixelSize: 2400)
            if !Task.isCancelled { image = result }
        }
    }
}
