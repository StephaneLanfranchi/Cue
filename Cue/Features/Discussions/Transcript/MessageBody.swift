import SwiftUI

struct MessageBody: View {
    let source: OpinionSource
    var directory: String? = nil

    var body: some View {
        let blocks = TranscriptBlock.parse(source.text)
        VStack(alignment: .leading, spacing: 12) {
            ForEach(blocks.indices, id: \.self) { index in
                switch blocks[index] {
                case let .code(fence, snippet, closed):
                    let code = OpinionSource(id: "\(source.id)-code-\(index)", label: String(localized: "Code snippet"),
                                             text: snippet, recipient: source.recipient)
                    if fence == "cue-prototype", closed, !snippet.isEmpty {
                        MockupPreview(html: snippet)
                    } else if let language = DiagramLanguage(fence: fence) {
                        InlineDiagram(source: code, media: .rendered(language, snippet)).id(code.text)
                    } else if fence == "svg" {
                        InlineDiagram(source: code, media: .diagram(snippet))
                    } else {
                        OpinionCodeBlock(source: code)
                    }
                case .prose(let text):
                    let parts = MarkdownParagraph.readingBlocks(text)
                    ForEach(parts.indices, id: \.self) { i in
                        if let image = TranscriptMedia.markdownImage(parts[i]) {
                            TranscriptMediaPreview(media: image, directory: directory)
                        } else {
                            MarkdownParagraph(value: parts[i], source: source)
                        }
                    }
                }
            }
        }.font(.system(.title3, design: .rounded))
    }
}

private struct InlineDiagram: View {
    let source: OpinionSource
    let media: TranscriptMedia
    @State private var showsSource = false
    @State private var useCodeBlock = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            let label = String(localized: "\(media.language?.rawValue ?? "SVG") source")
            if useCodeBlock {
                OpinionCodeBlock(source: source)
            } else {
                TranscriptMediaPreview(media: media, directory: nil, sourceLabel: label,
                                       onDiagramUnavailable: { useCodeBlock = true }) { showsSource = true }
                if media.language != nil || showsSource {
                    DisclosureGroup(label, isExpanded: $showsSource) {
                        OpinionCodeBlock(source: source)
                    }.font(.callout)
                }
            }
        }
        .onChange(of: source.id) { showsSource = false }
    }
}

private struct OpinionCodeBlock: View {
    let source: OpinionSource
    @State private var selection = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            OpinionText(source.text, style: .code, source: source, selection: $selection)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(10).background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 6))
            OpinionAction(source: selection.isEmpty ? source : source.excerpt(selection, code: true),
                          copyButton: .init(title: String(localized: "Copy Code"), text: source.text))
        }
    }
}

struct MarkdownParagraph: View {
    let value: String
    var source: OpinionSource?
    var style: OpinionText.Style = .message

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

    @ViewBuilder private func inline(_ value: String, style: OpinionText.Style) -> some View {
        if let source {
            OpinionText(value, style: style, source: source)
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

enum TranscriptBlock: Equatable {
    case prose(String)
    case code(language: String, text: String, closed: Bool)

    static func parse(_ text: String) -> [Self] {
        guard text.contains("```") else { return [.prose(text)] }
        var blocks = [Self]()
        var lines = [Substring]()
        var fenceLength = 0
        var language = ""
        for line in text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            let ticks = trimmed.prefix(while: { $0 == "`" }).count
            if fenceLength == 0, ticks >= 3, !trimmed.dropFirst(ticks).contains("`") {
                if !lines.isEmpty { blocks.append(.prose(lines.joined(separator: "\n"))) }
                lines.removeAll(keepingCapacity: true)
                fenceLength = ticks
                language = trimmed.dropFirst(ticks).trimmingCharacters(in: .whitespaces).lowercased()
            } else if fenceLength > 0, ticks >= fenceLength, ticks == trimmed.count {
                blocks.append(.code(language: language, text: lines.joined(separator: "\n"), closed: true))
                lines.removeAll(keepingCapacity: true)
                fenceLength = 0
            } else {
                lines.append(line)
            }
        }
        let tail = lines.joined(separator: "\n")
        if fenceLength > 0 { blocks.append(.code(language: language, text: tail, closed: false)) }
        else if !tail.isEmpty { blocks.append(.prose(tail)) }
        return blocks
    }
}
