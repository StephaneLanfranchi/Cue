import Foundation

enum NativeUMLParser {
    private enum Dialect { case mermaid, plantUML }

    static func mermaid(_ source: String) -> NativeDiagram? {
        var lines = statements(source, comment: "%%")
        guard !lines.isEmpty else { return nil }
        switch lines.removeFirst() {
        case "sequenceDiagram": return sequence(lines, dialect: .mermaid)
        case "classDiagram": return classes(lines, dialect: .mermaid)
        default: return nil
        }
    }

    static func plantUML(_ source: String) -> NativeDiagram? {
        var lines = statements(source, comment: "'")
        if lines.first == "@startuml" {
            guard lines.last == "@enduml" else { return nil }
            lines.removeLast()
            lines.removeFirst()
        }
        if lines.contains(where: { $0.hasPrefix("class ") || $0.hasPrefix("class\t") }) {
            return classes(lines, dialect: .plantUML)
        }
        return sequence(lines, dialect: .plantUML)
    }

    private static func statements(_ source: String, comment: String) -> [String] {
        source.split(whereSeparator: \.isNewline).map {
            $0.trimmingCharacters(in: .whitespaces)
        }.filter {
            !$0.isEmpty && (!$0.hasPrefix(comment) || $0.hasPrefix("%%{"))
        }
    }

    private struct Contents {
        var nodes: [NativeDiagram.Node] = []
        var edges: [NativeDiagram.Edge] = []
        var indices: [String: Int] = [:]
        let shape: NativeDiagram.Shape

        @discardableResult
        mutating func node(_ id: String, label: String? = nil) -> Int {
            if let index = indices[id] {
                if let label { nodes[index].label = label }
                return index
            }
            let index = nodes.count
            indices[id] = index
            nodes.append(.init(id: id, label: label ?? id, shape: shape))
            return index
        }

        mutating func connect(_ left: Substring, _ arrow: Substring, _ right: Substring,
                              label: Substring?, directed: Bool, dashed: Bool) {
            let lhs = String(left), rhs = String(right)
            node(lhs)
            node(rhs)
            let reversed = arrow.hasPrefix("<")
            edges.append(.init(from: reversed ? rhs : lhs, to: reversed ? lhs : rhs,
                               label: label.map(String.init) ?? "", directed: directed, dashed: dashed))
        }

        func diagram(_ kind: NativeDiagram.Kind) -> NativeDiagram? {
            nodes.isEmpty ? nil : .init(kind: kind, nodes: nodes, edges: edges)
        }
    }

    private static func sequence(_ lines: [String], dialect: Dialect) -> NativeDiagram? {
        var contents = Contents(shape: .box)
        for line in lines {
            if let participant = line.wholeMatch(of: #/participant\s+([\p{L}_]\w*)(?:\s+as\s+([^;{}]+))?/#) {
                let name = String(participant.1)
                if let alias = participant.2 {
                    if dialect == .mermaid {
                        contents.node(name, label: String(alias))
                    } else {
                        guard alias.wholeMatch(of: #/[\p{L}_]\w*/#) != nil else { return nil }
                        contents.node(String(alias), label: name)
                    }
                } else {
                    contents.node(name)
                }
                continue
            }
            if dialect == .plantUML,
               let participant = line.wholeMatch(of: #/participant\s+"([^"]+)"\s+as\s+([\p{L}_]\w*)/#) {
                contents.node(String(participant.2), label: String(participant.1))
                continue
            }
            guard let edge = line.wholeMatch(of: #/([\p{L}_]\w*)\s*(-->>|->>|-->|->|<--|<-)\s*([\p{L}_]\w*)(?:\s*:\s*([^;]+))?/#) else { return nil }
            let arrow = edge.2
            if dialect == .mermaid {
                guard !arrow.hasPrefix("<"), edge.4 != nil else { return nil }
            } else if arrow.contains(">>") {
                // A PlantUML open arrowhead is distinct from the filled arrowhead we can draw.
                return nil
            }
            contents.connect(edge.1, arrow, edge.3, label: edge.4,
                             directed: dialect == .plantUML || arrow.hasSuffix(">>"),
                             dashed: arrow.contains("--"))
        }
        return contents.diagram(.sequence)
    }

    private static func classes(_ lines: [String], dialect: Dialect) -> NativeDiagram? {
        var contents = Contents(shape: .classifier)
        var openClass: Int?
        for line in lines {
            if let index = openClass {
                if line == "}" {
                    openClass = nil
                } else {
                    guard member(line) else { return nil }
                    contents.nodes[index].members.append(line)
                }
                continue
            }

            var declaration = line
            var body: String?
            if let brace = line.firstIndex(of: "{") {
                declaration = line[..<brace].trimmingCharacters(in: .whitespaces)
                body = line[line.index(after: brace)...].trimmingCharacters(in: .whitespaces)
            }
            let classIndex: Int
            if let cls = declaration.wholeMatch(of: #/class\s+([\p{L}_]\w*)/#) {
                classIndex = contents.node(String(cls.1))
            } else if dialect == .mermaid,
                      let cls = declaration.wholeMatch(of: #/class\s+([\p{L}_]\w*)\["([^"]+)"\]/#) {
                classIndex = contents.node(String(cls.1), label: String(cls.2))
            } else if dialect == .plantUML,
                      let cls = declaration.wholeMatch(of: #/class\s+"([^"]+)"\s+as\s+([\p{L}_]\w*)/#) {
                classIndex = contents.node(String(cls.2), label: String(cls.1))
            } else if let field = line.wholeMatch(of: #/([\p{L}_]\w*)\s*:\s*(.+)/#), member(String(field.2)) {
                let index = contents.node(String(field.1))
                contents.nodes[index].members.append(String(field.2))
                continue
            } else if let edge = line.wholeMatch(of: #/([\p{L}_]\w*)\s*(-->|<--|--|\.\.>|<\.\.|\.\.)\s*([\p{L}_]\w*)(?:\s*:\s*([^;{}]+))?/#) {
                contents.connect(edge.1, edge.2, edge.3, label: edge.4,
                                 directed: edge.2 != "--" && edge.2 != "..", dashed: edge.2.contains("."))
                continue
            } else {
                return nil
            }
            if let body {
                if body.isEmpty {
                    openClass = classIndex
                } else {
                    guard body.last == "}" else { return nil }
                    let field = body.dropLast().trimmingCharacters(in: .whitespaces)
                    if !field.isEmpty {
                        guard member(field) else { return nil }
                        contents.nodes[classIndex].members.append(field)
                    }
                }
            }
        }
        return openClass == nil ? contents.diagram(.graph(.down)) : nil
    }

    private static func member(_ value: String) -> Bool {
        value.wholeMatch(of: #/[+#~\-]?\s*[\p{L}_][\w .,:\[\]?]*(?:\([\w .,:\[\]?]*\)[\w .:\[\]?]*)?/#) != nil
    }
}
