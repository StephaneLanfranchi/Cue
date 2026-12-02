import AppKit

@main
private enum DiagramRendererTests {
    @MainActor static func main() async throws {
        _ = NSApplication.shared
        let renderer = DiagramRenderer()
        let flow = "flowchart LR\n    A[Texte] --> B[Entier]\n    B --> C[Filtre positif]"
        let fixtures: [(DiagramLanguage, String)] = [
            (.mermaid, flow), (.mermaid, "sequenceDiagram\n    Cue->>Agent: Relire\n    Agent-->>Cue: Retour"),
            (.plantUML, "@startuml\nAlice -> Bob: Bonjour\n@enduml"), (.plantUML, "class Importeur\nImporteur --> Validateur"),
            (.mermaid, "classDiagram\nclass Importeur {\n+valider()\n}\nImporteur --> Rapport"),
            (.mermaid, "flowchart TD\nA{Valide} -->|Oui| B[Importer]\nA -->|Non| C[Corriger]"),
            (.graphviz, "digraph { rankdir=LR; Lire -> Valider -> Importer }"), (.graphviz, "graph { A -- B }")
        ]
        for (fence, language) in [("puml", DiagramLanguage.plantUML), ("PlantUML", .plantUML), ("DOT", .graphviz), ("graphviz", .graphviz)] {
            precondition(DiagramLanguage(fence: fence) == language)
        }
        for dark in [false, true] {
            for (language, source) in fixtures {
                guard let image = await renderer.image(for: source, language: language, dark: dark) else {
                    throw NSError(domain: "Échec du rendu " + language.rawValue, code: 1)
                }
                let bitmap = NSBitmapImageRep(cgImage: image)
                let background = try brightness(bitmap, x: 2, y: 2)
                precondition(dark ? background < 0.3 : background > 0.8)
                var contrastingPixels = 0
                for y in stride(from: 2, to: image.height, by: 4) {
                    for x in stride(from: 2, to: image.width, by: 4) {
                        if abs(try brightness(bitmap, x: x, y: y) - background) > 0.25 { contrastingPixels += 1 }
                    }
                }
                precondition(contrastingPixels > 25)
                let cached = await renderer.image(for: source, language: language, dark: dark)
                precondition(cached === image)
            }
        }
        for language in [DiagramLanguage.mermaid, .plantUML, .graphviz] {
            let invalid = await renderer.image(for: "not a diagram", language: language, dark: false)
            precondition(invalid == nil, "Invalid " + language.rawValue)
        }
        for (language, source): (DiagramLanguage, String) in [
            (.mermaid, "gantt\n    title Livraison"),
            (.mermaid, "sequenceDiagram\nA->>B: Début\nalt Succès\nB-->>A: OK\nend"),
            (.mermaid, "flowchart TD\nA --> B\nstyle A fill:#fff"),
            (.plantUML, "@startuml\nAlice -> Bob: Bonjour\n!include fichier.puml\n@enduml"),
            (.graphviz, "digraph { A -> B; subgraph cluster_x { C } }")
        ] {
            let image = await renderer.image(for: source, language: language, dark: false)
            precondition(image == nil, "Un bloc avancé doit rester intégralement en code.")
        }
        let sequence = try require(NativeDiagram.parse("sequenceDiagram\nA->>B: Demande\nB-->>A: Réponse", language: .mermaid))
        precondition(sequence.nodes.map(\.id) == ["A", "B"])
        precondition(sequence.edges.map(\.label) == ["Demande", "Réponse"])
        precondition(sequence.edges.map(\.dashed) == [false, true])
        let graph = try require(NativeDiagram.parse("graph { A -- B -- C }", language: .graphviz))
        precondition(graph.edges.count == 2 && graph.edges.allSatisfy { !$0.directed })
        let classes = try require(NativeDiagram.parse("classDiagram\nclass Importeur {\n+valider()\n}", language: .mermaid))
        precondition(classes.nodes.first?.members == ["+valider()"])
        print("Verified all four native diagram families, light and dark modes, caching and advanced-block source.")

    }

    private static func require<T>(_ value: T?) throws -> T {
        guard let value else { throw CocoaError(.fileReadCorruptFile) }
        return value
    }

    private static func brightness(_ image: NSBitmapImageRep, x: Int, y: Int) throws -> CGFloat {
        guard let color = image.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return max(color.redComponent, color.greenComponent, color.blueComponent)
    }
}
