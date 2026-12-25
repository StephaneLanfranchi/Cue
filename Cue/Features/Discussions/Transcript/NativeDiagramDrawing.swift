import CoreGraphics
import CoreText
import Foundation

/// Lays out the diagram in logical points and draws a bitmap without a window or graphics server.
enum NativeDiagramDrawing {
    static func image(_ diagram: NativeDiagram, dark: Bool) -> CGImage? {
        guard !diagram.nodes.isEmpty, diagram.nodes.count <= 100, diagram.edges.count <= 200 else { return nil }
        var indices: [String: Int] = [:]
        var textBytes = 0, textLines = 0
        func fits(_ text: String) -> Bool {
            textBytes += text.utf8.count
            guard textBytes <= 50_000 else { return false }
            textLines += 1 + text.utf8.reduce(0) { $0 + ($1 == 10 ? 1 : 0) }
            return textLines <= 2_000
        }
        for (index, node) in diagram.nodes.enumerated() {
            guard indices.updateValue(index, forKey: node.id) == nil, node.members.count <= 100,
                  fits(node.label), node.members.allSatisfy(fits) else { return nil }
        }
        guard diagram.edges.allSatisfy({ fits($0.label) }) else { return nil }
        // swift-format-ignore: NeverForceUnwrap
        let titleFont = CTFontCreateUIFontForLanguage(.emphasizedSystem, 14, nil)!
        // swift-format-ignore: NeverForceUnwrap
        let detailFont = CTFontCreateUIFontForLanguage(.system, 13, nil)!
        var scene = Scene(boxes: diagram.nodes.map { Box(node: $0, titleFont: titleFont, detailFont: detailFont) })
        var links: [Link] = []
        for edge in diagram.edges {
            guard let from = indices[edge.from], let to = indices[edge.to] else { return nil }
            links.append(Link(from: from, to: to, directed: edge.directed, dashed: edge.dashed,
                              label: edge.label.isEmpty ? nil : TextBlock(edge.label, font: detailFont)))
        }
        switch diagram.kind {
        case .sequence: scene.sequence(links)
        case .graph(let direction): scene.graph(links, direction: direction)
        }
        return scene.image(dark: dark)
    }
}

private struct TextBlock {
    private let lines: [CTLine]
    private let ascent: CGFloat
    private let lineHeight: CGFloat
    let size: CGSize

    init(_ text: String, font: CTFont) {
        let attributes: [NSAttributedString.Key: Any] = [
            .init(kCTFontAttributeName as String): font,
            .init(kCTForegroundColorFromContextAttributeName as String): true
        ]
        let paragraphs = text.components(separatedBy: "\n")
        var lines: [CTLine] = []
        var width: CGFloat = 0
        var ascent = CTFontGetAscent(font)
        var descent = CTFontGetDescent(font)
        for paragraph in paragraphs {
            let string = NSAttributedString(string: paragraph, attributes: attributes)
            let typesetter = CTTypesetterCreateWithAttributedString(string)
            var position = 0
            repeat {
                var count = CTTypesetterSuggestLineBreak(typesetter, position, 240)
                if count == 0, position < string.length {
                    count = (paragraph as NSString).rangeOfComposedCharacterSequence(at: position).length
                }
                let line = CTTypesetterCreateLine(typesetter, CFRange(location: position, length: count))
                var a: CGFloat = 0, d: CGFloat = 0
                width = max(width, CGFloat(CTLineGetTypographicBounds(line, &a, &d, nil)))
                ascent = max(ascent, a)
                descent = max(descent, d)
                lines.append(line)
                position += count
            } while position < string.length
        }
        self.lines = lines
        self.ascent = ceil(ascent)
        lineHeight = ceil(ascent + descent) + 2
        size = CGSize(width: ceil(width), height: lineHeight * CGFloat(lines.count))
    }

    func draw(_ ctx: CGContext, center: CGPoint, leftAligned: Bool = false) {
        let top = center.y - size.height / 2
        for (i, line) in lines.enumerated() {
            let width = CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil))
            ctx.saveGState()
            ctx.translateBy(x: center.x - (leftAligned ? size.width : width) / 2,
                            y: top + ascent + CGFloat(i) * lineHeight)
            ctx.scaleBy(x: 1, y: -1)
            ctx.textMatrix = .identity
            ctx.textPosition = .zero
            CTLineDraw(line, ctx)
            ctx.restoreGState()
        }
    }
}

private struct Box {
    let shape: NativeDiagram.Shape
    let title: TextBlock
    let members: TextBlock?
    var rect: CGRect

    init(node: NativeDiagram.Node, titleFont: CTFont, detailFont: CTFont) {
        title = TextBlock(node.label, font: titleFont)
        members = node.members.isEmpty ? nil : TextBlock(node.members.joined(separator: "\n"), font: detailFont)
        shape = node.shape
        let width = max(title.size.width, members?.size.width ?? 0)
        let height = title.size.height + (members.map { $0.size.height + 16 } ?? 0)
        let padding: CGFloat = shape == .diamond ? 2 : (shape == .ellipse ? 1.45 : 1)
        rect = CGRect(x: 0, y: 0, width: max(66, ceil((width + 26) * padding)),
                      height: max(38, ceil((height + 18) * padding)))
    }

    var center: CGPoint { CGPoint(x: rect.midX, y: rect.midY) }

    /// Intersect a ray from the center with the node boundary, including diamond and ellipse shapes.
    func port(toward other: CGPoint) -> CGPoint {
        let dx = other.x - rect.midX, dy = other.y - rect.midY
        let x = abs(dx) / (rect.width / 2), y = abs(dy) / (rect.height / 2)
        let factor: CGFloat
        switch shape {
        case .diamond: factor = x + y
        case .ellipse: factor = hypot(x, y)
        default: factor = max(x, y)
        }
        guard factor > 0 else { return center }
        return CGPoint(x: rect.midX + dx / factor, y: rect.midY + dy / factor)
    }

    func draw(_ ctx: CGContext, palette: Palette) {
        switch shape {
        case .ellipse: ctx.addEllipse(in: rect)
        case .diamond:
            ctx.addLines(between: [CGPoint(x: rect.midX, y: rect.minY), CGPoint(x: rect.maxX, y: rect.midY),
                                   CGPoint(x: rect.midX, y: rect.maxY), CGPoint(x: rect.minX, y: rect.midY)])
            ctx.closePath()
        case .rounded: ctx.addPath(CGPath(roundedRect: rect, cornerWidth: 9, cornerHeight: 9, transform: nil))
        default: ctx.addRect(rect)
        }
        ctx.setFillColor(palette.node)
        ctx.setStrokeColor(palette.edge)
        ctx.drawPath(using: .fillStroke)
        ctx.setFillColor(palette.text)
        if let members {
            let titleCenter = CGPoint(x: rect.midX, y: rect.minY + 9 + title.size.height / 2)
            title.draw(ctx, center: titleCenter)
            let divider = rect.minY + 17 + title.size.height
            ctx.move(to: CGPoint(x: rect.minX, y: divider))
            ctx.addLine(to: CGPoint(x: rect.maxX, y: divider))
            ctx.strokePath()
            members.draw(ctx, center: CGPoint(x: rect.minX + 13 + members.size.width / 2,
                                              y: divider + 8 + members.size.height / 2), leftAligned: true)
        } else {
            title.draw(ctx, center: center)
        }
    }
}

private struct Link {
    let from, to: Int
    let directed, dashed: Bool
    let label: TextBlock?
}

private struct Stroke {
    let points: [CGPoint]
    let arrow, dashed: Bool
}

private struct Caption {
    let text: TextBlock
    let center: CGPoint
    var rect: CGRect {
        CGRect(x: center.x - text.size.width / 2 - 3, y: center.y - text.size.height / 2 - 1,
               width: text.size.width + 6, height: text.size.height + 2)
    }
}

private struct Palette {
    let paper, node, text, edge: CGColor
    init(dark: Bool) {
        func color(_ rgb: Int) -> CGColor {
            CGColor(srgbRed: CGFloat(rgb >> 16) / 255, green: CGFloat(rgb >> 8 & 255) / 255,
                    blue: CGFloat(rgb & 255) / 255, alpha: 1)
        }
        paper = color(dark ? 0x232321 : 0xfaf9f6)
        node = color(dark ? 0x36342e : 0xeeeae0)
        text = color(dark ? 0xf0efe9 : 0x24231f)
        edge = color(dark ? 0xb3b0a7 : 0x605d54)
    }
}

private struct Scene {
    var boxes: [Box]
    var strokes: [Stroke] = []
    var captions: [Caption] = []

    mutating func sequence(_ links: [Link]) {
        var centers = [boxes[0].rect.width / 2]
        for i in boxes.indices.dropFirst() {
            centers.append(centers[i - 1] + (boxes[i - 1].rect.width + boxes[i].rect.width) / 2 + 38)
        }
        // Give every message enough horizontal space, including calls back to the same participant.
        for link in links {
            let left = min(link.from, link.to), right = max(link.from, link.to)
            let target = left == right ? right + 1 : right
            guard target < centers.count else { continue }
            let required = (link.label?.size.width ?? 0) + (left == right ? boxes[target].rect.width / 2 + 36 : 24)
            let deficit = required - (centers[target] - centers[left])
            if deficit > 0 { for i in target..<centers.count { centers[i] += deficit } }
        }
        // swift-format-ignore: NeverForceUnwrap
        let headHeight = boxes.map(\.rect.height).max()!
        for i in boxes.indices {
            boxes[i].rect.origin = CGPoint(x: centers[i] - boxes[i].rect.width / 2, y: 0)
        }
        var y = headHeight + 12
        for link in links {
            let a = centers[link.from], b = centers[link.to]
            if let label = link.label {
                let x = a == b ? a + 8 + label.size.width / 2 : (a + b) / 2
                captions.append(Caption(text: label, center: CGPoint(x: x, y: y + label.size.height / 2)))
                y += label.size.height + 5
            }
            var points = [CGPoint(x: a, y: y)]
            if a == b {
                points.append(CGPoint(x: a + 27, y: y))
                y += 18
                points.append(CGPoint(x: a + 27, y: y))
            }
            points.append(CGPoint(x: b, y: y))
            strokes.append(Stroke(points: points, arrow: link.directed, dashed: link.dashed))
            y += 21
        }
        let lifelines = boxes.indices.map { i in
            Stroke(points: [CGPoint(x: centers[i], y: boxes[i].rect.maxY), CGPoint(x: centers[i], y: y)],
                   arrow: false, dashed: true)
        }
        strokes.insert(contentsOf: lifelines, at: 0)
    }

    /// Assign ranks with a topological traversal, leaving DFS back edges for return lanes.
    private func ranks(_ links: [Link]) -> [Int] {
        var outgoing = Array(repeating: [Int](), count: boxes.count)
        for link in links { outgoing[link.from].append(link.to) }
        var visited = Array(repeating: false, count: boxes.count)
        var order: [Int] = []
        func visit(_ i: Int) {
            guard !visited[i] else { return }
            visited[i] = true
            for next in outgoing[i] { visit(next) }
            order.append(i)
        }
        for i in boxes.indices { visit(i) }
        var rank = Array(repeating: 0, count: boxes.count)
        var ranked = Set<Int>()
        for i in order.reversed() {
            ranked.insert(i)
            for next in outgoing[i] where !ranked.contains(next) {
                rank[next] = max(rank[next], rank[i] + 1)
            }
        }
        return rank
    }

    mutating func graph(_ links: [Link], direction: NativeDiagram.Direction) {
        let horizontal = direction == .right || direction == .left
        let sign: CGFloat = direction == .up || direction == .left ? -1 : 1
        func point(_ major: CGFloat, _ minor: CGFloat) -> CGPoint {
            horizontal ? CGPoint(x: sign * major, y: minor) : CGPoint(x: minor, y: sign * major)
        }
        let rank = ranks(links)
        let layers = Dictionary(grouping: boxes.indices, by: { rank[$0] })
        let majorSizes = boxes.map { horizontal ? $0.rect.width : $0.rect.height }
        let minorSizes = boxes.map { horizontal ? $0.rect.height : $0.rect.width }
        let adjacentLinks = links.filter { rank[$0.to] == rank[$0.from] + 1 }
        let parents = Dictionary(grouping: adjacentLinks, by: \.to)
        let widest = adjacentLinks.compactMap { $0.label?.size.width }.max() ?? 0
        let tallest = adjacentLinks.compactMap { $0.label?.size.height }.max() ?? 0
        let gap = max(48, (horizontal ? widest : tallest) + 30)
        let siblingGap = max(28, (horizontal ? tallest : widest) * 2 + 10)
        var majors = Array(repeating: CGFloat.zero, count: boxes.count)
        var minors = majors
        var layerLengths: [CGFloat] = []
        var depth: CGFloat = 0
        // swift-format-ignore: NeverForceUnwrap
        let lastRank = rank.max()!
        for r in 0...lastRank {
            guard let indices = layers[r] else { continue }
            // Place siblings near their parents even when declarations list them in a different order.
            let layer = indices.sorted { lhs, rhs in
                func predecessorCenter(_ i: Int) -> CGFloat {
                    guard let inputs = parents[i] else { return 0 }
                    return inputs.reduce(0) { $0 + minors[$1.from] } / CGFloat(inputs.count)
                }
                let a = predecessorCenter(lhs), b = predecessorCenter(rhs)
                return a == b ? lhs < rhs : a < b
            }
            // swift-format-ignore: NeverForceUnwrap
            let length = layer.map { majorSizes[$0] }.max()!
            layerLengths.append(length)
            let breadth = layer.reduce(0) { $0 + minorSizes[$1] } + CGFloat(layer.count - 1) * siblingGap
            var offset = -breadth / 2
            for i in layer {
                majors[i] = depth + length / 2
                minors[i] = offset + minorSizes[i] / 2
                let center = point(majors[i], minors[i])
                boxes[i].rect.origin = CGPoint(x: center.x - boxes[i].rect.width / 2,
                                               y: center.y - boxes[i].rect.height / 2)
                offset += minorSizes[i] + siblingGap
            }
            depth += length + gap
        }
        // swift-format-ignore: NeverForceUnwrap
        var rail = boxes.indices.map { minors[$0] + minorSizes[$0] / 2 }.max()! + 22
        var drawn = Set<[Int]>()
        for link in links {
            let i = link.from, j = link.to
            let adjacent = rank[j] == rank[i] + 1
            let unique = drawn.insert([i, j]).inserted
            let points: [CGPoint]
            let caption: CGPoint
            if adjacent && unique {
                let a = boxes[i].port(toward: boxes[j].center)
                let b = boxes[j].port(toward: boxes[i].center)
                points = [a, b]
                caption = CGPoint(x: (a.x + b.x) / 2, y: (a.y + b.y) / 2)
            } else {
                // Skipping a rank, returning to a previous rank, or looping takes an outside lane.
                let a = majors[i] + majorSizes[i] / 2, b = majors[j] - majorSizes[j] / 2
                let bendA = majors[i] + layerLengths[rank[i]] / 2 + 14
                let bendB = majors[j] - layerLengths[rank[j]] / 2 - 14
                points = [point(a, minors[i]), point(bendA, minors[i]), point(bendA, rail),
                          point(bendB, rail), point(bendB, minors[j]), point(b, minors[j])]
                let captionOffset = (horizontal ? link.label?.size.height : link.label?.size.width) ?? 0
                caption = point((bendA + bendB) / 2, rail + captionOffset / 2 + 5)
                rail += captionOffset + 20
            }
            strokes.append(Stroke(points: points, arrow: link.directed, dashed: link.dashed))
            if let label = link.label { captions.append(Caption(text: label, center: caption)) }
        }
    }

    func image(dark: Bool) -> CGImage? {
        var bounds = boxes.reduce(CGRect.null) { $0.union($1.rect) }
        for stroke in strokes {
            for p in stroke.points { bounds = bounds.union(CGRect(origin: p, size: .zero)) }
        }
        for caption in captions { bounds = bounds.union(caption.rect) }
        bounds = bounds.insetBy(dx: -16, dy: -16).integral
        // Preserve labels at a readable scale. Overlarge diagrams fall back to their complete source.
        let scale = min(2, 4096 / max(bounds.width, bounds.height),
                        sqrt(6_000_000 / (bounds.width * bounds.height)))
        guard scale >= 0.8 else { return nil }
        let width = Int(ceil(bounds.width * scale)), height = Int(ceil(bounds.height * scale))
        guard let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                  bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        let palette = Palette(dark: dark)
        ctx.setFillColor(palette.paper)
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        ctx.translateBy(x: 0, y: CGFloat(height))
        ctx.scaleBy(x: scale, y: -scale)
        ctx.translateBy(x: -bounds.minX, y: -bounds.minY)
        ctx.setLineWidth(1.35)
        ctx.setLineJoin(.round)
        ctx.setLineCap(.round)
        for stroke in strokes {
            ctx.setStrokeColor(palette.edge)
            ctx.setLineDash(phase: 0, lengths: stroke.dashed ? [5, 4] : [])
            ctx.addLines(between: stroke.points)
            ctx.strokePath()
            if stroke.arrow, let tip = stroke.points.last {
                let previous = stroke.points[stroke.points.count - 2]
                let angle = atan2(tip.y - previous.y, tip.x - previous.x)
                let left = CGPoint(x: tip.x - 8 * cos(angle - 0.45), y: tip.y - 8 * sin(angle - 0.45))
                let right = CGPoint(x: tip.x - 8 * cos(angle + 0.45), y: tip.y - 8 * sin(angle + 0.45))
                ctx.addLines(between: [tip, left, right])
                ctx.closePath()
                ctx.setFillColor(palette.edge)
                ctx.fillPath()
            }
        }
        ctx.setLineDash(phase: 0, lengths: [])
        for box in boxes { box.draw(ctx, palette: palette) }
        for caption in captions {
            ctx.setFillColor(palette.paper)
            ctx.fill(caption.rect)
            ctx.setFillColor(palette.text)
            caption.text.draw(ctx, center: caption.center)
        }
        return ctx.makeImage()
    }
}
