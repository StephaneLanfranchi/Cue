import AppKit
import WebKit
@testable import Cue

@main
struct MockupTests {
    @MainActor static func main() async throws {
        let html = """
            <!doctype html><html lang="fr"><meta charset="utf-8"><title>Réglages</title>
            <button onclick="this.textContent='Enregistré'">Enregistrer</button>
            <pre>
            ```
            </pre></html>
            """
        let reply = "Essayez le bouton.\n\n````cue-prototype\n" + html + "\n````"
        precondition(TranscriptBlock.parse(reply) == [
            .prose("Essayez le bouton.\n"), .code(language: "cue-prototype", text: html, closed: true)
        ])
        precondition(TranscriptBlock.parse("```html\n<p>Example</p>\n```") == [
            .code(language: "html", text: "<p>Example</p>", closed: true)
        ])
        precondition(TranscriptBlock.parse("```cue-prototype\n<p>") == [
            .code(language: "cue-prototype", text: "<p>", closed: false)
        ])

        _ = NSApplication.shared
        let document = MockupDocument(html: html) { preconditionFailure("Preview failed") }
        let view = document.makeWebView()
        view.frame = NSRect(x: 0, y: 0, width: 680, height: 480)
        for _ in 0..<200 {
            if view.title == "Réglages" { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        precondition(view.title == "Réglages", "Document did not load")
        let label = try await view.evaluateJavaScript("document.querySelector('button').click(); document.querySelector('button').textContent")
        precondition(label as? String == "Enregistré")
        let blocked = try await view.callAsyncJavaScript("""
            try { await fetch('data:text/plain,test'); return false } catch { return true }
            """, arguments: [:], in: nil, contentWorld: .page)
        precondition(blocked as? Bool == true, "The preview must apply its content security policy")
        print("Verified prototype delivery, interaction and resource restrictions")
    }
}
