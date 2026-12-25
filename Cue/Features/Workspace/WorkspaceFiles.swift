import AppKit
import Quartz
import SwiftUI
import UniformTypeIdentifiers

enum WorkspaceDisk {
    static let previewLimit = 64 * 1024

    static func root(_ directory: String) throws -> URL {
        guard directory.hasPrefix("/") else { throw MailError(String(localized: "This project has no local folder.")) }
        let root = URL(fileURLWithPath: directory).standardizedFileURL.resolvingSymlinksInPath()
        guard try root.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true else {
            throw MailError(String(localized: "The project path doesn’t point to a folder."))
        }
        return root
    }

    static func checked(_ url: URL, in root: URL) throws -> URL {
        let resolved = url.standardizedFileURL.resolvingSymlinksInPath()
        guard resolved.isFileURL, resolved.pathComponents.starts(with: root.pathComponents) else {
            throw MailError(String(localized: "This link points outside the project."))
        }
        return resolved
    }

    struct Entry: Identifiable {
        let url: URL
        let isDirectory: Bool
        var id: URL { url }
    }

    static func entries(in directory: String, folder: URL?) async throws -> [Entry] {
        let root = try root(directory)
        let folder = try checked(folder ?? root, in: root)
        let keys: Set<URLResourceKey> = [.isDirectoryKey]
        let urls = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: Array(keys))
        return try urls.filter { $0.lastPathComponent != ".git" }.map { url in
            try Task.checkCancellation()
            let resolved = try? checked(url, in: root)
            return Entry(url: url, isDirectory: (try? resolved?.resourceValues(forKeys: keys).isDirectory) == true)
        }.sorted {
            if $0.isDirectory != $1.isDirectory { return $0.isDirectory }
            return $0.url.lastPathComponent.localizedStandardCompare($1.url.lastPathComponent) == .orderedAscending
        }
    }

    enum Preview {
        case text(String, truncated: Bool)
        case quickLook(URL)
    }

    static func preview(_ url: URL, directory: String) async throws -> Preview {
        let file = try checked(url, in: root(directory))
        let values = try file.resourceValues(forKeys: [.isRegularFileKey])
        guard values.isRegularFile == true else { throw MailError(String(localized: "This item isn’t a regular file.")) }
        if let type = UTType(filenameExtension: file.pathExtension), type.conforms(to: .image) || type.conforms(to: .pdf)
            || type.conforms(to: .audiovisualContent) || type.conforms(to: .rtf) {
            return .quickLook(file)
        }
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        let data = try handle.read(upToCount: previewLimit + 1) ?? Data()
        if data.contains(0) { return .quickLook(file) }
        let truncated = data.count > previewLimit
        let prefix = data.prefix(previewLimit)
        if let text = String(data: prefix, encoding: .utf8) { return .text(text, truncated: truncated) }
        // A byte limit can split the final UTF-8 scalar.
        if truncated {
            for trailing in 1...3 {
                if let text = String(data: prefix.dropLast(trailing), encoding: .utf8) { return .text(text, truncated: true) }
            }
        }
        return .quickLook(file)
    }
}

private struct WorkspaceLoad<Key: Equatable, Value, Content: View>: View {
    let key: Key
    let load: () async throws -> Value
    @ViewBuilder let content: (Value) -> Content
    @State private var result: Result<Value, Error>?

    var body: some View {
        Group {
            switch result {
            case .success(let value): content(value)
            case .failure(let error): WorkspaceNotice(text: error.localizedDescription)
            case nil: ProgressView().controlSize(.small).accessibilityLabel("Loading")
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .task(id: key) {
            result = nil
            let value: Result<Value, Error>
            do { value = .success(try await load()) } catch { value = .failure(error) }
            if !Task.isCancelled { result = value }
        }
    }
}

private struct WorkspaceNotice: View {
    let text: String
    var body: some View {
        Label(text, tabler: "info-circle", size: 16).font(.callout).foregroundStyle(ReviewColor.muted).multilineTextAlignment(.center)
            .textSelection(.enabled).padding().frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

private struct WorkspaceBar: View {
    let title: String
    var back: (() -> Void)?
    let refresh: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            if let back {
                Button(action: back) { TablerIcon("arrow-left", size: 16).frame(width: 28, height: 28) }
                    .accessibilityLabel("Back").cueTooltip(String(localized: "Back"))
            }
            Text(title).font(.body.weight(.semibold)).lineLimit(1).truncationMode(.middle).cueTooltip(title)
            Spacer(minLength: 4)
            Button(action: refresh) { TablerIcon("refresh", size: 16).frame(width: 28, height: 28) }
                .accessibilityLabel("Refresh").cueTooltip(String(localized: "Refresh"))
        }
        .buttonStyle(WorkspaceRowStyle()).padding(.horizontal, 8).frame(minHeight: 38)
        Divider()
    }
}

private struct WorkspaceRow: View {
    let name: String
    let icon: String
    var detail: String?
    let select: () -> Void

    var body: some View {
        Button(action: select) {
            HStack(spacing: 8) {
                TablerIcon(icon, size: 16).foregroundStyle(ReviewColor.muted).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(name).foregroundStyle(ReviewColor.text).lineLimit(1).truncationMode(.middle)
                    if let detail { Text(detail).font(.callout).foregroundStyle(ReviewColor.muted).lineLimit(1).truncationMode(.middle) }
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 8).padding(.vertical, 6).frame(minHeight: 32).contentShape(Rectangle())
        }.buttonStyle(WorkspaceRowStyle()).cueTooltip([name, detail].compactMap { $0 }.joined(separator: "\n"))
    }
}

private struct WorkspaceQuickLook: NSViewRepresentable {
    let url: URL

    func makeNSView(context: Context) -> QLPreviewView { QLPreviewView(frame: .zero, style: .normal) }
    func updateNSView(_ view: QLPreviewView, context: Context) {
        if (view.previewItem?.previewItemURL as URL?) != url { view.previewItem = url as NSURL }
    }
}

private struct WorkspaceText: View {
    let text: String
    let truncated: Bool
    var body: some View {
        ScrollView {
            Text(verbatim: text).font(.system(.callout, design: .monospaced)).lineSpacing(3).textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .topLeading).padding(12)
        }
        if truncated {
            Divider()
            Text("Preview limited to the first 64 KiB.").font(.callout).foregroundStyle(ReviewColor.muted).padding(6)
        }
    }
}

private struct WorkspacePreview: View {
    let url: URL
    let directory: String
    var body: some View {
        WorkspaceLoad(key: url, load: { try await WorkspaceDisk.preview(url, directory: directory) }) { preview in
            switch preview {
            case let .text(text, truncated):
                if text.isEmpty { WorkspaceNotice(text: String(localized: "This file is empty.")) }
                else { VStack(spacing: 0) { WorkspaceText(text: text, truncated: truncated) } }
            case .quickLook(let file): WorkspaceQuickLook(url: file)
            }
        }
    }
}

struct WorkspaceFiles: View {
    let directory: String
    @State private var folders: [URL] = []
    @State private var file: URL?
    @State private var revision = 0

    var body: some View {
        VStack(spacing: 0) {
            WorkspaceBar(title: file?.lastPathComponent ?? folders.last?.lastPathComponent ?? URL(fileURLWithPath: directory).lastPathComponent,
                         back: file == nil && folders.isEmpty ? nil : back) { revision += 1 }
            if let file {
                WorkspacePreview(url: file, directory: directory).id(revision)
            } else {
                WorkspaceLoad(key: folders.last, load: { try await WorkspaceDisk.entries(in: directory, folder: folders.last) }) { entries in
                    if entries.isEmpty { WorkspaceNotice(text: String(localized: "This folder is empty.")) }
                    else {
                        List(entries) { entry in
                            WorkspaceRow(name: entry.url.lastPathComponent, icon: entry.isDirectory ? "folder" : "file") {
                                if entry.isDirectory { folders.append(entry.url) } else { file = entry.url }
                            }
                        }.listStyle(.plain)
                    }
                }.id(revision)
            }
        }.onChange(of: directory) { folders = []; file = nil; revision += 1 }
    }

    private func back() {
        if file != nil { file = nil } else if !folders.isEmpty { folders.removeLast() }
    }
}

struct ArtifactReference: Identifiable {
    let url: URL
    let path: String
    var id: URL { url }

    // Markdown destinations, inline code, then bare path-like words. Only existing project files qualify.
    // swift-format-ignore: NeverUseForceTry
    private static let references = try! NSRegularExpression(pattern:
        #"\]\(\s*(?:<([^>\n]+)>|([^\s)]+))(?:\s+"[^"\n]*")?\s*\)|`([^`\n]+)`|([^\s<>()\[\]{}`"'|]+)"#)

    static func files(in directory: String, messages: [Message]) async throws -> [Self] {
        let root = try WorkspaceDisk.root(directory)
        var result: [Self] = []
        var examined = Set<String>()
        var files = Set<URL>()
        for message in messages.reversed() {
            try Task.checkCancellation()
            let body = message.body as NSString
            references.enumerateMatches(in: message.body, range: NSRange(location: 0, length: body.length)) { match, _, stop in
                if Task.isCancelled { stop.pointee = true; return }
                guard let match, let group = (1..<match.numberOfRanges).first(where: { match.range(at: $0).location != NSNotFound }) else { return }
                var path = body.substring(with: match.range(at: group))
                if group == 4 {
                    guard path.contains("/") || path.contains(".") else { return }
                    path = path.trimmingCharacters(in: CharacterSet(charactersIn: "*"))
                    while let last = path.last, ".,:;!?".contains(last) { path.removeLast() }
                }
                guard examined.insert(path).inserted else { return }
                if path.hasPrefix("file://"), let url = URL(string: path), (url.host ?? "").isEmpty || url.host == "localhost" {
                    path = url.path
                } else {
                    guard !path.contains("://") else { return }
                    path = path.removingPercentEncoding ?? path
                }
                path = path.replacingOccurrences(of: #"(?:#L\d+(?:-L?\d+)?|:\d+(?::\d+)?)$"#, with: "", options: .regularExpression)
                let candidate = URL(fileURLWithPath: (path as NSString).expandingTildeInPath, relativeTo: root)
                guard let file = try? WorkspaceDisk.checked(candidate, in: root),
                      (try? file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true,
                      files.insert(file).inserted else { return }
                let relative = file.pathComponents.dropFirst(root.pathComponents.count).joined(separator: "/")
                result.append(Self(url: file, path: relative))
            }
        }
        try Task.checkCancellation()
        return result
    }
}

struct WorkspaceArtifacts: View {
    let directory: String
    let messages: [Message]
    let initialURL: URL?
    @State private var selected: URL?
    @State private var revision = 0

    init(directory: String, messages: [Message], initialURL: URL? = nil) {
        self.directory = directory
        self.messages = messages
        self.initialURL = initialURL
        _selected = State(initialValue: initialURL)
    }

    var body: some View {
        VStack(spacing: 0) {
            WorkspaceBar(title: selected?.lastPathComponent ?? String(localized: "Referenced files"), back: selected == nil ? nil : { selected = nil }) {
                revision += 1
            }
            if let selected {
                WorkspacePreview(url: selected, directory: directory).id(revision)
            } else {
                WorkspaceLoad(key: messages, load: { try await ArtifactReference.files(in: directory, messages: messages) }) { artifacts in
                    if artifacts.isEmpty { WorkspaceNotice(text: String(localized: "No project files are referenced in these messages.")) }
                    else {
                        List(artifacts) { artifact in
                            WorkspaceRow(name: artifact.url.lastPathComponent, icon: "file", detail: artifact.path) { selected = artifact.url }
                        }.listStyle(.plain)
                    }
                }.id(revision)
            }
        }.onChange(of: directory) { selected = nil; revision += 1 }
            .onChange(of: messages.first?.thread) { selected = nil }
            .onChange(of: initialURL) { selected = initialURL }
    }
}

private enum ChangeGroup: String, CaseIterable {
    case working, staged, untracked
    var title: String {
        switch self {
        case .working: String(localized: "Unstaged")
        case .staged: String(localized: "Staged")
        case .untracked: String(localized: "Untracked")
        }
    }
}

private struct WorkspaceChange: Identifiable {
    let group: ChangeGroup
    let path: String
    let status: String
    var id: String { path }
    var statusDescription: String {
        switch status {
        case "A": String(localized: "Added")
        case "D": String(localized: "Deleted")
        case "M": String(localized: "Modified")
        case "T": String(localized: "Type changed")
        case "U": String(localized: "Conflict")
        case "?": String(localized: "New file")
        default: status
        }
    }
}

private enum WorkspaceGit {
    enum RepositoryError: LocalizedError {
        case outsideRepository
        var errorDescription: String? { String(localized: "This folder is outside a Git repository.") }
    }

    struct Output {
        var data = Data()
        var truncated = false
        var string: String { String(decoding: data, as: UTF8.self) }
    }

    // Drain both streams concurrently even after reaching the display limit, so Git can exit.
    private static func read(_ handle: FileHandle, limit: Int) async throws -> Output {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                do {
                    var output = Output()
                    while let chunk = try handle.read(upToCount: 32 * 1024), !chunk.isEmpty {
                        let count = min(chunk.count, limit - output.data.count)
                        output.data.append(chunk.prefix(count))
                        if count < chunk.count { output.truncated = true }
                    }
                    continuation.resume(returning: output)
                } catch { continuation.resume(throwing: error) }
            }
        }
    }

    static func run(_ arguments: [String], at root: URL, limit: Int) async throws -> Output {
        try Task.checkCancellation()
        let process = Process()
        let output = Pipe(), errors = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        process.currentDirectoryURL = root
        process.arguments = ["--no-optional-locks", "--no-pager", "--literal-pathspecs", "-c", "core.fsmonitor=false",
                             "-c", "core.untrackedCache=false", "-c", "diff.autoRefreshIndex=false", "-c", "color.ui=false"] + arguments
        process.environment = ["PATH": "/usr/bin:/bin", "HOME": FileManager.default.homeDirectoryForCurrentUser.path,
                               "LC_ALL": "C", "GIT_TERMINAL_PROMPT": "0"]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = output
        process.standardError = errors
        try process.run()
        return try await withTaskCancellationHandler {
            async let stdout = read(output.fileHandleForReading, limit: limit)
            async let stderr = read(errors.fileHandleForReading, limit: 8192)
            let (result, diagnostic) = try await (stdout, stderr)
            process.waitUntilExit()
            try Task.checkCancellation()
            guard process.terminationStatus == 0 else {
                let lines = diagnostic.string.split(whereSeparator: \.isNewline)
                let error = String(lines.first(where: { $0.hasPrefix("fatal:") }) ?? lines.first ?? "")
                if error.hasPrefix("fatal: not a git repository") {
                    throw RepositoryError.outsideRepository
                }
                throw MailError(error.isEmpty ? String(localized: "Couldn’t read Git state (code \(process.terminationStatus)).") : error)
            }
            return result
        } onCancel: {
            if process.isRunning { process.terminate() }
        }
    }

    private static let diff = ["diff", "--no-ext-diff", "--no-textconv", "--no-renames", "--relative"]

    static func changes(in directory: String) async throws -> [WorkspaceChange] {
        let root = try WorkspaceDisk.root(directory)
        var result: [WorkspaceChange] = []
        for group in [ChangeGroup.untracked, .staged, .working] {
            var arguments = group == .untracked ? ["ls-files", "--others", "--exclude-standard"] : diff + ["--name-status"]
            if group == .staged { arguments.append("--cached") }
            let output = try await run(arguments + ["-z", "--", "."], at: root, limit: 4 * 1024 * 1024)
            guard !output.truncated else { throw MailError(String(localized: "The list of changes exceeds 4 MiB.")) }
            var fields = output.data.split(separator: 0).makeIterator()
            var seen = Set<String>()
            while let field = fields.next() {
                let code = group == .untracked ? "?" : String(decoding: field, as: UTF8.self)
                let name = group == .untracked ? field : fields.next()
                guard let name, let path = String(data: name, encoding: .utf8) else {
                    throw MailError(String(localized: "Git returned an unreadable filename."))
                }
                if seen.insert(path).inserted { result.append(WorkspaceChange(group: group, path: path, status: code)) }
            }
        }
        return result
    }

    static func patch(for change: WorkspaceChange, in directory: String) async throws -> Output {
        let root = try WorkspaceDisk.root(directory)
        let scope = change.group == .staged ? ["--cached"] : []
        return try await run(diff + scope + ["--patch", "--", change.path], at: root, limit: WorkspaceDisk.previewLimit)
    }
}

struct SessionGitSummary {
    let branch: String
    let added: Int
    let removed: Int
    let changedFiles: Int

    /// Counts all changed paths in the project, including untracked files. Line totals compare
    /// tracked working-tree contents with HEAD (the empty tree before the first commit).
    static func read(directory: String) async throws -> Self? {
        let root = try WorkspaceDisk.root(directory)
        let status: WorkspaceGit.Output
        do {
            status = try await WorkspaceGit.run(["status", "--porcelain=v2", "-z", "--branch", "--no-ahead-behind",
                                                 "--renames", "--untracked-files=all", "--", "."], at: root, limit: 4 * 1024 * 1024)
        } catch WorkspaceGit.RepositoryError.outsideRepository {
            return nil
        }
        guard !status.truncated else { throw MailError(String(localized: "The list of changes exceeds 4 MiB.")) }
        var head = "", branch = "", changedFiles = 0, trackedFiles = 0
        var records = status.data.split(separator: 0).makeIterator()
        while let record = records.next() {
            try Task.checkCancellation()
            if record.first == UInt8(ascii: "#") {
                let header = String(decoding: record, as: UTF8.self).split(separator: " ", maxSplits: 2)
                guard header.count == 3 else { continue }
                if header[1] == "branch.head" { branch = String(header[2]) }
                if header[1] == "branch.oid" { head = String(header[2]) }
            } else {
                changedFiles += 1
                if record.first != UInt8(ascii: "?") { trackedFiles += 1 }
                if record.first == UInt8(ascii: "2") { _ = records.next() } // Original path of a rename or copy.
            }
        }
        guard !head.isEmpty, !branch.isEmpty else { throw MailError(String(localized: "Git didn’t return the current revision.")) }
        if branch == "(detached)" { branch = "HEAD · " + head.prefix(8) }
        if trackedFiles == 0 { return Self(branch: branch, added: 0, removed: 0, changedFiles: changedFiles) }
        if head == "(initial)" {
            // Without -w, hash-object computes the repository-format-specific ID without writing it.
            let tree = try await WorkspaceGit.run(["hash-object", "-t", "tree", "--stdin"], at: root, limit: 128)
            head = tree.string.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let diff = try await WorkspaceGit.run(["diff", "--no-ext-diff", "--no-textconv", "--find-renames", "--relative",
                                               "--shortstat", head, "--", "."], at: root, limit: 1024)
        var added = 0, removed = 0
        // WorkspaceGit sets LC_ALL=C. Binary files contribute to the file count only.
        for field in diff.string.split(separator: ",") {
            let words = field.split(whereSeparator: \.isWhitespace)
            guard words.count >= 2, let count = Int(words[0]) else { continue }
            if words[1].hasPrefix("insertion") { added = count }
            if words[1].hasPrefix("deletion") { removed = count }
        }
        return Self(branch: branch, added: added, removed: removed, changedFiles: changedFiles)
    }
}

struct WorkspaceChanges: View {
    let directory: String
    @State private var selected: WorkspaceChange?
    @State private var revision = 0

    var body: some View {
        VStack(spacing: 0) {
            WorkspaceBar(title: selected?.path ?? String(localized: "Git status"), back: selected == nil ? nil : { selected = nil }) { revision += 1 }
            Group {
                if let selected {
                    if selected.group == .untracked {
                        WorkspacePreview(url: URL(fileURLWithPath: directory).appendingPathComponent(selected.path), directory: directory)
                    } else {
                        WorkspaceLoad(key: selected.path, load: { try await WorkspaceGit.patch(for: selected, in: directory) }) { output in
                            if output.data.isEmpty { WorkspaceNotice(text: String(localized: "No differences for this file.")) }
                            else { VStack(spacing: 0) { WorkspaceText(text: output.string, truncated: output.truncated) } }
                        }
                    }
                } else {
                    WorkspaceLoad(key: directory, load: { try await WorkspaceGit.changes(in: directory) }) { changes in
                        if changes.isEmpty { WorkspaceNotice(text: String(localized: "No changes in this folder.")) }
                        else {
                            List {
                                ForEach(ChangeGroup.allCases, id: \.self) { group in
                                    let items = changes.filter { $0.group == group }
                                    if !items.isEmpty {
                                        Section(group.title) {
                                            ForEach(items) { change in
                                                WorkspaceRow(name: change.path, icon: "file", detail: change.statusDescription) { selected = change }
                                            }
                                        }
                                    }
                                }
                            }.listStyle(.plain)
                        }
                    }
                }
            }.id(revision)
        }.onChange(of: directory) { selected = nil; revision += 1 }
    }
}
