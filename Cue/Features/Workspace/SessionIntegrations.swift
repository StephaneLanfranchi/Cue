import Foundation

struct SessionIntegrations: Sendable {
    struct Server: Identifiable, Sendable {
        let name: String
        let port: Int?
        var id: String { name }
    }

    let servers: [Server]
    let serversNote: String?

    /// Lists local declarations. Reading a configuration never starts its server.
    static func read(directory: String) async -> Self {
        await Task.detached(priority: .utility) { inventory(directory: directory) }.value
    }

    private static func inventory(directory: String) -> Self {
        let project = URL(fileURLWithPath: directory, isDirectory: true).standardizedFileURL.resolvingSymlinksInPath()
        guard directory.hasPrefix("/"), (try? project.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true else {
            let message = String(localized: "Couldn’t access the project folder.")
            return Self(servers: [], serversNote: message)
        }

        var servers = [Server]()
        var serversNote: String?
        do {
            if let file = try configuration(project.appending(path: ".claude/launch.json"), in: project) {
                let configurations = try jsonObject(file)["configurations"] ?? []
                guard let entries = configurations as? [Any] else { throw CocoaError(.fileReadCorruptFile) }
                var seen = Set<String>()
                for entry in entries {
                    guard let row = entry as? [String: Any], let name = row["name"] as? String, isLabel(name),
                          seen.insert(name).inserted else {
                        serversNote = String(localized: "Some preview configurations are unreadable or duplicated.")
                        continue
                    }
                    var port: Int?
                    if let rawPort = row["port"] {
                        if let number = rawPort as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
                           let value = rawPort as? Int, (1...65535).contains(value) { port = value }
                        else { serversNote = String(localized: "A configured port is invalid.") }
                    }
                    servers.append(Server(name: name, port: port))
                }
            }
        } catch { serversNote = String(localized: "Couldn’t read .claude/launch.json.") }
        return Self(servers: servers, serversNote: serversNote)
    }

    private static func isLabel(_ name: String) -> Bool {
        !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
            name.rangeOfCharacter(from: .controlCharacters) == nil
    }

    /// A missing configuration is normal. Report inaccessible, oversized, or invalid files separately.
    private static func configuration(_ url: URL, in project: URL? = nil) throws -> URL? {
        let file = url.standardizedFileURL.resolvingSymlinksInPath()
        if let project, !file.pathComponents.starts(with: project.pathComponents) { throw CocoaError(.fileReadNoPermission) }
        do {
            let values = try file.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
            guard values.isRegularFile == true, let size = values.fileSize, size <= 8 * 1024 * 1024 else {
                throw CocoaError(.fileReadCorruptFile)
            }
            return file
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
            return nil
        }
    }

    private static func jsonObject(_ file: URL) throws -> [String: Any] {
        let data = try Data(contentsOf: file)
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return object
    }
}
