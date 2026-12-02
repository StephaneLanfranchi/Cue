import AppKit
import ImageIO

/// Visuals rendered locally from a transcript.
enum TranscriptMedia: Equatable {
    case image(label: String, path: String)
    case diagram(String)
    case rendered(DiagramLanguage, String)

    static func markdownImage(_ line: String) -> Self? {
        let text = line.trimmingCharacters(in: .whitespaces)
        guard text.hasPrefix("!["), text.hasSuffix(")"), let split = text.range(of: "](") else { return nil }
        let label = String(text[text.index(text.startIndex, offsetBy: 2)..<split.lowerBound])
        var path = String(text[split.upperBound..<text.index(before: text.endIndex)])
        if path.hasPrefix("<"), path.hasSuffix(">") { path = String(path.dropFirst().dropLast()) }
        guard !path.isEmpty, !path.contains("]("), !path.contains("\n") else { return nil }
        return .image(label: label, path: path)
    }

    var language: DiagramLanguage? {
        if case .rendered(let language, _) = self { return language }
        return nil
    }

    var label: String {
        switch self {
        case .image(let label, _): return label.isEmpty ? String(localized: "Image") : label
        case .diagram: return String(localized: "Diagram")
        case .rendered(let language, _): return String(localized: "\(language.rawValue) diagram")
        }
    }

    private static func localFile(_ path: String, in directory: String?) -> URL? {
        let project = directory.map { URL(fileURLWithPath: $0, isDirectory: true) }
        let manager = FileManager.default
        let codexHome = ProcessInfo.processInfo.environment["CODEX_HOME"].map { URL(fileURLWithPath: $0) }
            ?? manager.homeDirectoryForCurrentUser.appending(path: ".codex")
        let candidate: URL
        if let url = URL(string: path), url.scheme != nil {
            guard url.isFileURL, url.host(percentEncoded: false).map({ $0.isEmpty || $0 == "localhost" }) ?? true else { return nil }
            candidate = url
        } else {
            let decoded = path.removingPercentEncoding ?? path
            guard decoded.hasPrefix("/") || project != nil else { return nil }
            candidate = URL(fileURLWithPath: decoded, relativeTo: project)
        }
        let file = candidate.standardizedFileURL.resolvingSymlinksInPath()
        let roots = [project, codexHome.appending(path: "generated_images")].compactMap { $0 }
        guard roots.contains(where: { file.pathComponents.starts(with: $0.standardizedFileURL.resolvingSymlinksInPath().pathComponents) }) else { return nil }
        return file
    }

    func preview(in directory: String?, maxPixelSize: Int = 1360, dark: Bool = false) async -> CGImage? {
        switch self {
        case .rendered(let language, let source):
            return await DiagramRenderer.shared.image(for: source, language: language, dark: dark)
        case .diagram(let svg):
            return Self.svgPreview(svg)
        case .image(_, let path):
            return Self.filePreview(path, in: directory, maxPixelSize: maxPixelSize)
        }
    }

    private static func svgPreview(_ svg: String) -> CGImage? {
        // CoreSVG draws a static document. It needs no WebView, script engine or base URL.
        let data = Data(svg.utf8)
        guard data.count <= 512_000, !svg.localizedCaseInsensitiveContains("<!DOCTYPE"),
              let document = try? XMLDocument(data: data, options: [.nodeLoadExternalEntitiesNever]),
              document.rootElement()?.localName == "svg", let image = NSImage(data: data), image.size.width > 0, image.size.height > 0,
              max(image.size.width, image.size.height) <= 4096 else { return nil }
        return image.cgImage(forProposedRect: nil, context: nil, hints: nil)
    }

    private static func filePreview(_ path: String, in directory: String?, maxPixelSize: Int) -> CGImage? {
        guard let file = localFile(path, in: directory),
              let info = try? file.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]), info.isRegularFile == true,
              let size = info.fileSize, size <= 64 * 1024 * 1024 else { return nil }
        if file.pathExtension.lowercased() == "svg" {
            guard size <= 512_000, let svg = try? String(contentsOf: file, encoding: .utf8) else { return nil }
            return svgPreview(svg)
        }
        guard let source = CGImageSourceCreateWithURL(file as CFURL, nil) else { return nil }
        let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                        kCGImageSourceCreateThumbnailWithTransform: true,
                                        kCGImageSourceThumbnailMaxPixelSize: maxPixelSize]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }
}
