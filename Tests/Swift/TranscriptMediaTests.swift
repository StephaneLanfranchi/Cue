import AppKit

@main
private enum TranscriptMediaTests {
    static func main() async throws {
        let manager = FileManager.default
        let root = manager.temporaryDirectory.appending(path: UUID().uuidString)
        let project = root.appending(path: "project", directoryHint: .isDirectory)
        try manager.createDirectory(at: project, withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: root) }

        let diagram = """
        <svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 100 80"><rect width="100" height="80" fill="white"/>
        <rect x="10" y="40" width="20" height="40" fill="blue"/><text x="5" y="15">Total</text></svg>
        """
        let graph = try require(await TranscriptMedia.diagram(diagram).preview(in: nil))
        precondition(graph.width > 0 && graph.height > 0 && graph.width * 80 == graph.height * 100)
        let bitmap = NSBitmapImageRep(cgImage: graph)
        let bar = try require(bitmap.colorAt(x: graph.width / 5, y: graph.height * 3 / 4)?.usingColorSpace(.deviceRGB))
        precondition(bar.blueComponent > 0.9 && bar.redComponent < 0.1)

        let file = project.appending(path: "Bar chart.png")
        try require(bitmap.representation(using: .png, properties: [:])).write(to: file)
        for path in [file.path, file.absoluteString, "Bar%20chart.png"] {
            let media = try require(TranscriptMedia.markdownImage("![Total](<\(path)>)"))
            let thumbnail = try require(await media.preview(in: project.path, maxPixelSize: 50))
            precondition(thumbnail.width == 50 && thumbnail.height == 40)
            let original = await media.preview(in: project.path)
            precondition(media.label == "Total" && original?.width == graph.width)
        }
        let outside = root.appending(path: "outside.png")
        try manager.copyItem(at: file, to: outside)
        try manager.createSymbolicLink(at: project.appending(path: "alias.png"), withDestinationURL: outside)
        for path in [outside.path, "../outside.png", "alias.png", "absent.png", "https://example.invalid/photo.png", "file://remote/photo.png"] {
            let image = await TranscriptMedia.image(label: "Image", path: path).preview(in: project.path)
            precondition(image == nil)
        }
        let invalid = await TranscriptMedia.diagram("<!DOCTYPE svg><svg/>").preview(in: nil)
        precondition(invalid == nil)
        precondition(TranscriptMedia.markdownImage("Un paragraphe") == nil)
    }

    private static func require<T>(_ value: T?) throws -> T {
        guard let value else { throw CocoaError(.fileReadCorruptFile) }
        return value
    }
}
