import Foundation

/// Parses only graph statements that can be represented by the native renderer.
enum NativeGraphParser {
    static func mermaid(_ source: String) -> NativeDiagram? {
        var input = Input(source[...])
        var graph = Graph()
        input.skipMermaidSeparators()
        guard let header = input.identifier(), ["graph", "flowchart"].contains(header),
              let orientation = input.identifier(), let direction = direction(orientation) else { return nil }
        input.skipSpaces()
        guard input.isMermaidSeparator else { return nil }

        while true {
            input.skipMermaidSeparators()
            if input.text.isEmpty { break }
            guard var from = mermaidNode(&input, graph: &graph) else { return nil }
            while !input.isMermaidSeparator && !input.text.isEmpty {
                let directed: Bool
                let dashed: Bool
                var label = ""
                if input.take("-->") { (directed, dashed) = (true, false) }
                else if input.take("---") { (directed, dashed) = (false, false) }
                else if input.take("-.->") { (directed, dashed) = (true, true) }
                else if input.take("-.-") { (directed, dashed) = (false, true) }
                else if input.take("--"), let text = input.mermaidLabel(ending: "-->") {
                    (directed, dashed) = (true, false)
                    label = text
                } else { return nil }
                input.skipSpaces()
                if label.isEmpty, input.take("|") {
                    guard let text = input.mermaidLabel(ending: "|") else { return nil }
                    label = text
                }
                guard let to = mermaidNode(&input, graph: &graph) else { return nil }
                graph.edges.append(.init(from: from, to: to, label: label, directed: directed, dashed: dashed))
                from = to
            }
        }
        return graph.diagram(direction)
    }

    private static func mermaidNode(_ input: inout Input, graph: inout Graph) -> String? {
        guard let id = input.identifier(hyphenated: true),
              !["end", "subgraph", "direction", "click", "style", "class", "classDef", "linkStyle"].contains(id)
        else { return nil }
        input.skipSpaces()
        let shape: NativeDiagram.Shape
        let closing: String
        if input.take("[") {
            guard !input.text.hasPrefix("/"), !input.text.hasPrefix("\\") else { return nil }
            (shape, closing) = (.box, "]")
        }
        else if input.take("((") { (shape, closing) = (.ellipse, "))") }
        else if input.take("(") { (shape, closing) = (.rounded, ")") }
        else if input.take("{") { (shape, closing) = (.diamond, "}") }
        else {
            graph.add(id, shape: .box)
            return id
        }
        guard let label = input.mermaidLabel(ending: closing) else { return nil }
        graph.add(id, shape: shape)
        graph.nodes[id]?.shape = shape
        graph.nodes[id]?.label = label
        input.skipSpaces()
        return id
    }

    static func dot(_ source: String) -> NativeDiagram? {
        var input = Input(source[...])
        var graph = Graph()
        let strict = input.dotKeyword("strict")
        let directed = input.dotKeyword("digraph")
        guard directed || input.dotKeyword("graph") else { return nil }
        if !input.dotTake("{") {
            guard input.dotID() != nil, input.dotTake("{") else { return nil }
        }

        var orientation = NativeDiagram.Direction.down
        var defaultShape = NativeDiagram.Shape.ellipse
        var strictEdges: [String: Set<String>] = [:]
        while !input.dotTake("}") {
            if input.dotTake(";") { continue }
            if input.dotKeyword("graph") {
                guard let attributes = input.dotAttributes(), attributes.count == 1,
                      let value = attributes["rankdir"], let axis = direction(value, dot: true) else { return nil }
                orientation = axis
                continue
            }
            if input.dotKeyword("node") {
                guard let attributes = input.dotAttributes(), attributes.count == 1,
                      let value = attributes["shape"], let shape = dotShape(value) else { return nil }
                defaultShape = shape
                continue
            }
            guard let first = input.dotID() else { return nil }
            if first == "rankdir", input.dotTake("=") {
                guard let value = input.dotID(), let axis = direction(value, dot: true) else { return nil }
                orientation = axis
                continue
            }
            graph.add(first, shape: defaultShape)
            var from = first
            let start = graph.edges.count
            while input.dotTake(directed ? "->" : "--") {
                guard let to = input.dotID() else { return nil }
                if strict {
                    guard strictEdges[from, default: []].insert(to).inserted else { return nil }
                    if !directed { strictEdges[to, default: []].insert(from) }
                }
                graph.add(to, shape: defaultShape)
                graph.edges.append(.init(from: from, to: to, directed: directed))
                from = to
            }
            guard let attributes = input.dotAttributes() else { return nil }
            if graph.edges.count == start {
                if let value = attributes["shape"] {
                    guard let shape = dotShape(value) else { return nil }
                    graph.nodes[first]?.shape = shape
                }
                if let label = attributes["label"] { graph.nodes[first]?.label = label }
                guard attributes.keys.allSatisfy({ ["shape", "label"].contains($0) }) else { return nil }
            } else {
                guard attributes.keys.allSatisfy({ ["label", "style"].contains($0) }),
                      ["solid", "dashed"].contains(attributes["style"] ?? "solid") else { return nil }
                for index in start..<graph.edges.count {
                    graph.edges[index].label = attributes["label"] ?? ""
                    graph.edges[index].dashed = attributes["style"] == "dashed"
                }
            }
        }
        input.skipDOTWhitespace()
        guard input.text.isEmpty else { return nil }
        return graph.diagram(orientation)
    }

    private static func direction(_ text: String, dot: Bool = false) -> NativeDiagram.Direction? {
        switch text {
        case "TD" where !dot, "TB": .down
        case "BT": .up
        case "LR": .right
        case "RL": .left
        default: nil
        }
    }

    private static func dotShape(_ name: String) -> NativeDiagram.Shape? {
        switch name {
        case "box", "rect", "rectangle": .box
        case "ellipse", "oval": .ellipse
        case "diamond": .diamond
        default: nil
        }
    }

    private struct Graph {
        var nodes: [String: NativeDiagram.Node] = [:]
        var order: [String] = []
        var edges: [NativeDiagram.Edge] = []

        mutating func add(_ id: String, shape: NativeDiagram.Shape) {
            guard nodes[id] == nil else { return }
            order.append(id)
            nodes[id] = .init(id: id, label: id, shape: shape)
        }

        func diagram(_ direction: NativeDiagram.Direction) -> NativeDiagram? {
            guard !nodes.isEmpty else { return nil }
            return NativeDiagram(kind: .graph(direction), nodes: order.compactMap { nodes[$0] }, edges: edges)
        }
    }

    private struct Input {
        var text: Substring

        init(_ text: Substring) { self.text = text }

        mutating func take(_ literal: String) -> Bool {
            guard text.hasPrefix(literal) else { return false }
            text = text.dropFirst(literal.count)
            return true
        }

        mutating func skipSpaces() {
            text = text.drop { $0 == " " || $0 == "\t" }
        }

        mutating func identifier(hyphenated: Bool = false) -> String? {
            skipSpaces()
            func isPart(_ c: Character) -> Bool { c.isLetter || c.isNumber || c == "_" }
            let start = text.startIndex
            while let first = text.first {
                if isPart(first) { text.removeFirst() }
                else if hyphenated, first == "-", text.dropFirst().first.map(isPart) == true { text.removeFirst() }
                else { break }
            }
            return text.startIndex == start ? nil : String(text.base[start..<text.startIndex])
        }

        var isMermaidSeparator: Bool {
            text.first?.isNewline == true || text.hasPrefix(";") || (text.hasPrefix("%%") && !text.hasPrefix("%%{"))
        }

        mutating func skipMermaidSeparators() {
            skipSpaces()
            while isMermaidSeparator {
                if text.hasPrefix("%%") { text = text.drop { !$0.isNewline } }
                else { text.removeFirst() }
                skipSpaces()
            }
        }

        mutating func mermaidLabel(ending: String) -> String? {
            skipSpaces()
            let label: String
            if text.first == "\"" {
                guard let value = quoted(dot: false) else { return nil }
                label = value
                skipSpaces()
            } else {
                let start = text.startIndex
                while let c = text.first, !text.hasPrefix(ending) {
                    guard !c.isNewline, !"\"[]{}()<>|`;".contains(c) else { return nil }
                    text.removeFirst()
                }
                label = text.base[start..<text.startIndex].trimmingCharacters(in: .whitespaces)
            }
            guard take(ending), !label.isEmpty, !label.contains("<"), !label.contains("`"),
                  !label.contains("#") else { return nil }
            return label
        }

        mutating func skipDOTWhitespace() {
            text = text.drop(while: \.isWhitespace)
            while take("//") {
                text = text.drop { !$0.isNewline }.drop(while: \.isWhitespace)
            }
        }

        mutating func dotTake(_ value: String) -> Bool {
            skipDOTWhitespace()
            return take(value)
        }

        mutating func dotKeyword(_ keyword: String) -> Bool {
            var probe = self
            probe.skipDOTWhitespace()
            guard probe.identifier()?.lowercased() == keyword else { return false }
            self = probe
            return true
        }

        mutating func dotID() -> String? {
            skipDOTWhitespace()
            if text.first == "\"" { return quoted(dot: true) }
            guard let id = identifier(),
                  !["strict", "digraph", "graph", "node", "edge", "subgraph"].contains(id.lowercased()),
                  id.first?.isNumber != true || id.allSatisfy(\.isNumber) else { return nil }
            return id
        }

        mutating func quoted(dot: Bool) -> String? {
            guard take("\"") else { return nil }
            var value = ""
            while let c = text.popFirst() {
                if c == "\"" { return value }
                if c == "\\" {
                    guard dot, let escaped = text.popFirst() else { return nil }
                    switch escaped {
                    case "n": value.append("\n")
                    case "\\", "\"": value.append(escaped)
                    default: return nil
                    }
                } else {
                    guard !c.isNewline else { return nil }
                    value.append(c)
                }
            }
            return nil
        }

        mutating func dotAttributes() -> [String: String]? {
            var values: [String: String] = [:]
            while dotTake("[") {
                while !dotTake("]") {
                    guard let key = dotID(), dotTake("="), let value = dotID() else { return nil }
                    values[key] = value
                    if !dotTake(",") { _ = dotTake(";") }
                }
            }
            return values
        }
    }
}
