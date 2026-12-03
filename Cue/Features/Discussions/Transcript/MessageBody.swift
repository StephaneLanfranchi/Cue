import SwiftUI

struct MessageBody: View {
    let text: String
    let accessibilityName: String
    var directory: String? = nil

    var body: some View {
        let chunks = text.components(separatedBy: "```")
        VStack(alignment: .leading, spacing: 12) {
            ForEach(chunks.indices, id: \.self) { index in
                if !index.isMultiple(of: 2) {
                    let lines = chunks[index].split(maxSplits: 1, omittingEmptySubsequences: false, whereSeparator: \.isNewline)
                    let content = lines.last ?? ""
                    let hasClosingFence = index + 1 < chunks.count
                    let snippet = String(hasClosingFence && content.last?.isNewline == true ? content.dropLast() : content)
                    let fence = lines.first?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
                    if let language = DiagramLanguage(fence: fence) {
                        InlineDiagram(text: snippet, media: .rendered(language, snippet)).id(snippet)
                    } else if fence == "svg" {
                        InlineDiagram(text: snippet, media: .diagram(snippet))
                    } else {
                        TranscriptCodeBlock(text: snippet)
                    }
                } else {
                    let parts = MarkdownParagraph.readingBlocks(chunks[index])
                    ForEach(parts.indices, id: \.self) { i in
                        if let image = TranscriptMedia.markdownImage(parts[i]) {
                            TranscriptMediaPreview(media: image, directory: directory)
                        } else {
                            MarkdownParagraph(value: parts[i], accessibilityName: accessibilityName)
                        }
                    }
                }
            }
        }.font(.system(.title3, design: .rounded))
    }
}

private struct InlineDiagram: View {
    let text: String
    let media: TranscriptMedia
    @State private var showsSource = false
    @State private var useCodeBlock = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            let label = String(localized: "\(media.language?.rawValue ?? "SVG") source")
            if useCodeBlock {
                TranscriptCodeBlock(text: text)
            } else {
                TranscriptMediaPreview(media: media, directory: nil, sourceLabel: label,
                                       onDiagramUnavailable: { useCodeBlock = true }) { showsSource = true }
                if media.language != nil || showsSource {
                    DisclosureGroup(label, isExpanded: $showsSource) {
                        TranscriptCodeBlock(text: text)
                    }.font(.callout)
                }
            }
        }
        .onChange(of: text) { showsSource = false }
    }
}

private struct TranscriptCodeBlock: View {
    let text: String

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            TranscriptText(text, style: .code, accessibilityName: String(localized: "Code snippet"))
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(10).background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 6))
            TranscriptCopyButton(title: String(localized: "Copy Code"), text: text)
        }
    }
}

struct MarkdownParagraph: View {
    let value: String
    var accessibilityName: String?
    var style: TranscriptText.Style = .message

    private static func isTable(_ lines: [String]) -> Bool {
        lines.count >= 2 && lines[1].contains("---") && lines.allSatisfy { $0.hasPrefix("|") }
    }

    private static func heading(_ value: String) -> String? {
        guard !value.contains("\n"), value.hasPrefix("#"), let space = value.firstIndex(of: " "),
              value[..<space].allSatisfy({ $0 == "#" }) else { return nil }
        return String(value[value.index(after: space)...])
    }

    // Keep adjacent prose paragraphs selectable in one gesture. Tables and headings retain their layout.
    static func readingBlocks(_ chunk: String) -> [String] {
        let text = chunk.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return [] }
        if text.contains("!["), text.contains("\n") {
            let lines = text.components(separatedBy: "\n")
            if lines.contains(where: { TranscriptMedia.markdownImage($0) != nil }) {
                var blocks = [String]()
                var prose = [String]()
                for line in lines {
                    if TranscriptMedia.markdownImage(line) != nil {
                        blocks += readingBlocks(prose.joined(separator: "\n"))
                        prose.removeAll(keepingCapacity: true)
                        blocks.append(line)
                    } else {
                        prose.append(line)
                    }
                }
                return blocks + readingBlocks(prose.joined(separator: "\n"))
            }
        }
        var blocks = [String]()
        var prose = [String]()
        for part in text.components(separatedBy: "\n\n") {
            if isTable(part.components(separatedBy: .newlines)) || heading(part) != nil {
                if !prose.isEmpty { blocks.append(prose.joined(separator: "\n\n")); prose.removeAll() }
                blocks.append(part)
            } else { prose.append(part) }
        }
        if !prose.isEmpty { blocks.append(prose.joined(separator: "\n\n")) }
        return blocks
    }

    @ViewBuilder private func inline(_ value: String, style: TranscriptText.Style) -> some View {
        if let accessibilityName {
            TranscriptText(value, style: style, accessibilityName: accessibilityName)
        } else {
            Text((try? AttributedString(markdown: value, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)))
                 ?? AttributedString(value))
        }
    }

    var body: some View {
        let lines = value.components(separatedBy: .newlines)
        if Self.isTable(lines) {
            ScrollView(.horizontal) {
                Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 7) {
                    ForEach(lines.indices.filter { $0 != 1 }, id: \.self) { row in
                        GridRow {
                            let cells = lines[row].trimmingCharacters(in: CharacterSet(charactersIn: "|"))
                                .components(separatedBy: "|")
                            ForEach(cells.indices, id: \.self) { column in
                                inline(cells[column].trimmingCharacters(in: .whitespaces), style: .cell(header: row == 0))
                                    .font(row == 0 ? .subheadline.bold() : .subheadline)
                                    .frame(maxWidth: 180, alignment: .leading)
                            }
                        }
                        if row == 0 { Divider().gridCellUnsizedAxes(.horizontal) }
                    }
                }
            }
        } else if let title = Self.heading(value) {
            inline(title, style: .heading).font(.headline)
        } else {
            inline(value, style: style).lineSpacing(5)
        }
    }
}
