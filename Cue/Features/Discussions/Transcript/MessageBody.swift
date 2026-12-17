import SwiftUI

struct MessageBody: View {
    let text: String
    let accessibilityName: String
    var directory: String? = nil

    var body: some View {
        let blocks = TranscriptBlock.parse(text)
        VStack(alignment: .leading, spacing: 12) {
            ForEach(blocks.indices, id: \.self) { index in
                switch blocks[index] {
                case let .code(fence, snippet, closed):
                    if fence == "cue-prototype", closed, !snippet.isEmpty {
                        MockupPreview(html: snippet)
                    } else if let language = DiagramLanguage(fence: fence) {
                        InlineDiagram(text: snippet, media: .rendered(language, snippet)).id(snippet)
                    } else if fence == "svg" {
                        InlineDiagram(text: snippet, media: .diagram(snippet))
                    } else {
                        TranscriptCodeBlock(text: snippet, language: fence)
                    }
                case .prose(let text):
                    let parts = MarkdownParagraph.readingBlocks(text)
                    ForEach(parts.indices, id: \.self) { i in
                        if let image = TranscriptMedia.markdownImage(parts[i]) {
                            TranscriptMediaPreview(media: image, directory: directory)
                        } else {
                            MarkdownParagraph(value: parts[i], accessibilityName: accessibilityName)
                        }
                    }
                }
            }
        }.font(Font(CueTypography.message))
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
    var language = ""
    @State private var moreCodeAtEnd = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ScrollView(.horizontal) {
                TranscriptText(text, style: .code, accessibilityName: String(localized: "Code snippet"))
                    .padding(14)
            }
            .scrollBounceBehavior(.basedOnSize)
            .onScrollGeometryChange(for: Bool.self) { geometry in
                geometry.contentSize.width - geometry.visibleRect.maxX > 1
            } action: { _, more in moreCodeAtEnd = more }
            .overlay(alignment: .trailing) {
                if moreCodeAtEnd {
                    LinearGradient(colors: [ReviewColor.code.opacity(0), ReviewColor.code],
                                   startPoint: .leading, endPoint: .trailing)
                        .frame(width: 20).allowsHitTesting(false)
                }
            }
            ReviewColor.rule
            HStack(spacing: 8) {
                if !language.isEmpty {
                    Text(verbatim: language).font(.callout.monospaced()).lineLimit(1)
                        .foregroundStyle(ReviewColor.muted)
                }
                Spacer(minLength: 0)
                TranscriptCopyButton(title: String(localized: "Copy Code"), text: text).fixedSize()
            }
            .padding(.leading, 14).padding(.trailing, 8).padding(.vertical, 4)
            .background(ReviewColor.list)
        }
        .background(ReviewColor.code)
        .clipShape(RoundedRectangle(cornerRadius: 9))
        .overlay { RoundedRectangle(cornerRadius: 9).strokeBorder(ReviewColor.border).allowsHitTesting(false) }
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
        var blocks = [String]()
        var prose = [String]()
        func flushProse() {
            let value = prose.joined(separator: "\n").trimmingCharacters(in: .newlines)
            if !value.isEmpty { blocks.append(value) }
            prose.removeAll(keepingCapacity: true)
        }

        for part in text.components(separatedBy: "\n\n") {
            let lines = part.components(separatedBy: "\n")
            if isTable(lines) {
                flushProse()
                blocks.append(part)
                continue
            }
            if !prose.isEmpty { prose.append("") }
            for line in lines {
                if heading(line) != nil || (line.contains("![") && TranscriptMedia.markdownImage(line) != nil) {
                    flushProse()
                    blocks.append(line)
                } else {
                    prose.append(line)
                }
            }
        }
        flushProse()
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
                                    .font(row == 0 ? .callout.bold() : .callout)
                                    .frame(maxWidth: 180, alignment: .leading)
                            }
                        }
                        if row == 0 { Divider().gridCellUnsizedAxes(.horizontal) }
                    }
                }
            }
        } else if let title = Self.heading(value) {
            let level: TranscriptText.Style = value.hasPrefix("###") ? .subheading : .heading
            inline(title, style: level).font(Font(level.font)).accessibilityAddTraits(.isHeader)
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
