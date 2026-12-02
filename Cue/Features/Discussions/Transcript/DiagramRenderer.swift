import CoreGraphics
import Foundation

enum DiagramLanguage: String, Sendable {
    case mermaid = "Mermaid"
    case plantUML = "PlantUML"
    case graphviz = "Graphviz"

    init?(fence: String) {
        switch fence.lowercased() {
        case "mermaid": self = .mermaid
        case "plantuml", "puml": self = .plantUML
        case "graphviz", "dot": self = .graphviz
        default: return nil
        }
    }
}

struct NativeDiagram: Sendable {
    enum Direction: Sendable { case down, up, right, left }
    enum Kind: Sendable { case graph(Direction), sequence }
    enum Shape: Sendable { case box, rounded, diamond, ellipse, classifier }

    struct Node: Sendable {
        let id: String
        var label: String
        var shape: Shape
        var members: [String] = []
    }

    struct Edge: Sendable {
        let from: String
        let to: String
        var label: String = ""
        var directed: Bool = true
        var dashed: Bool = false
    }

    let kind: Kind
    let nodes: [Node]
    let edges: [Edge]

    static func parse(_ source: String, language: DiagramLanguage) -> Self? {
        switch language {
        case .mermaid: return NativeGraphParser.mermaid(source) ?? NativeUMLParser.mermaid(source)
        case .plantUML: return NativeUMLParser.plantUML(source)
        case .graphviz: return NativeGraphParser.dot(source)
        }
    }
}

/// Serializes layout off the main thread and shares bitmaps between transcript views.
actor DiagramRenderer {
    static let shared = DiagramRenderer()
    private let cache = NSCache<NSString, CGImage>()

    init() {
        cache.totalCostLimit = 32 * 1024 * 1024
    }

    func image(for source: String, language: DiagramLanguage, dark: Bool) -> CGImage? {
        guard !source.isEmpty, source.utf8.count <= 50_000 else { return nil }
        let key = (language.rawValue + (dark ? "dark:" : "light:") + source) as NSString
        if let image = cache.object(forKey: key) { return image }
        guard !Task.isCancelled, let diagram = NativeDiagram.parse(source, language: language),
              let image = NativeDiagramDrawing.image(diagram, dark: dark) else { return nil }
        cache.setObject(image, forKey: key, cost: image.bytesPerRow * image.height)
        return image
    }
}
