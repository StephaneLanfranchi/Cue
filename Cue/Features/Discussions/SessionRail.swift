import SwiftUI

struct SessionRail: View {
    let project: Project?
    let messages: [Message]
    let discussionCaffeine: Binding<Bool>?
    @Environment(CaffeineMode.self) private var caffeine
    let openTool: (WorkspaceTool) -> Void
    let openFile: (URL) -> Void
    let openServer: (URL) -> Void

    @State private var integrations: SessionIntegrations?
    @State private var git: SessionGitSummary?
    @State private var gitError: String?
    @State private var files: [ArtifactReference] = []
    @State private var fileError: String?
    @State private var expandedFiles = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            section(String(localized: "Environment")) {
                row("device-laptop", String(localized: "This Mac"))
                if let project {
                    Button { openTool(.files) } label: {
                        HStack(spacing: 7) {
                            row("folder-open", project.name)
                            Spacer(minLength: 0)
                            Text((project.directory as NSString).abbreviatingWithTildeInPath)
                                .font(.caption).lineLimit(1).truncationMode(.middle).foregroundStyle(ReviewColor.muted)
                        }
                    }.help(project.directory)
                    if let git { row("git-branch", git.branch) }
                }
            }
            if let discussionCaffeine {
                section(String(localized: "Conversation")) {
                    Toggle(String(localized: "Caffeine Mode"), isOn: discussionCaffeine)
                        .toggleStyle(.switch).controlSize(.small)
                        .accessibilityHint(String(localized: "Keeps the display awake during tasks in this conversation."))
                    if caffeine.isEnabled {
                        note(String(localized: "Global mode also keeps the display awake while idle."))
                        Button(String(localized: "Turn Off Global Mode")) { caffeine.isEnabled = false }
                            .buttonStyle(.link).font(.callout)
                    } else {
                        note(String(localized: "Keeps the display awake during tasks in this thread."))
                    }
                }
            }
            if let project, let thread = messages.first?.thread {
                section(String(localized: "Shared plan")) {
                    SharedPlanView(project: project.directory, thread: thread)
                        .id(messages.first?.location)
                }
            }
            if project != nil {
                if !files.isEmpty || fileError != nil {
                    section(String(localized: "Referenced files")) {
                        ForEach(expandedFiles ? files[...] : files.prefix(5)) { file in
                            Button { openFile(file.url) } label: {
                                row(["png", "jpg", "jpeg", "heic", "webp", "gif"].contains(file.url.pathExtension.lowercased())
                                    ? "photo" : "file-text", file.url.lastPathComponent)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }.help(file.path)
                        }
                        if let fileError { note(fileError) }
                        if files.count > 5 { more($expandedFiles, total: files.count) }
                    }
                }
                if git != nil || gitError != nil {
                    section(String(localized: "Changes")) {
                        if let git {
                            Button { openTool(.changes) } label: {
                                HStack(spacing: 8) {
                                    TablerIcon("file-diff").foregroundStyle(.secondary)
                                    Text("+\(git.added)").foregroundStyle(.green)
                                    Text("−\(git.removed)").foregroundStyle(.red)
                                    Spacer()
                                    Text(git.changedFiles == 1 ? String(localized: "1 file") : String(localized: "\(git.changedFiles) files"))
                                        .foregroundStyle(.secondary)
                                }.monospacedDigit().contentShape(Rectangle())
                            }.help(String(localized: "Open the project diff. Line counts cover tracked files."))
                        } else if let gitError { note(gitError) }
                    }
                }
                if let integrations, !integrations.servers.isEmpty || integrations.serversNote != nil {
                    section(String(localized: "Preview servers")) {
                        ForEach(integrations.servers) { server in
                            if let port = server.port, let url = URL(string: "http://localhost:\(port)") {
                                Button { openServer(url) } label: {
                                    HStack {
                                        row("server", server.name)
                                        Spacer()
                                        Text("localhost:\(port)").font(.caption).foregroundStyle(.secondary)
                                    }.contentShape(Rectangle())
                                }.help(String(localized: "Open the configured address in your browser"))
                            } else { row("server", server.name) }
                        }
                        if let message = integrations.serversNote { note(message) }
                    }
                }
            }
            ConversationTasks(project: project, messages: messages)
                .id(messages.first?.location)
        }
        .buttonStyle(WorkspaceRowStyle())
        .task(id: project?.directory) {
            guard let project else { return }
            while !Task.isCancelled {
                async let inventory = SessionIntegrations.read(directory: project.directory)
                do {
                    let latest = try await SessionGitSummary.read(directory: project.directory)
                    guard !Task.isCancelled else { return }
                    git = latest
                    gitError = nil
                } catch {
                    guard !Task.isCancelled else { return }
                    git = nil
                    gitError = String(localized: "Git status unavailable")
                }
                let latest = await inventory
                guard !Task.isCancelled else { return }
                integrations = latest
                try? await Task.sleep(for: .seconds(30))
            }
        }
        .task(id: messages.last?.id) {
            guard let project, !messages.isEmpty else {
                files = []
                fileError = nil
                return
            }
            do {
                let found = try await ArtifactReference.files(in: project.directory, messages: messages)
                guard !Task.isCancelled else { return }
                files = found
                fileError = nil
            } catch {
                guard !Task.isCancelled else { return }
                files = []
                fileError = String(localized: "Unable to read files")
            }
        }
    }

    private func section<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.caption.weight(.semibold)).foregroundStyle(ReviewColor.muted).accessibilityAddTraits(.isHeader)
            content()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, 9)
        .overlay(alignment: .bottom) { Divider() }
    }

    private func row(_ icon: String, _ title: String) -> some View {
        HStack(spacing: 9) {
            TablerIcon(icon, size: 16).foregroundStyle(ReviewColor.muted)
            Text(title).lineLimit(1).truncationMode(.middle)
        }.frame(minHeight: 25)
    }

    private func note(_ text: String) -> some View {
        Text(text).font(.callout).foregroundStyle(ReviewColor.muted)
    }

    private func more(_ expanded: Binding<Bool>, total: Int) -> some View {
        Button(expanded.wrappedValue ? String(localized: "Show Less") : String(localized: "Show All (\(total))")) {
            expanded.wrappedValue.toggle()
        }.font(.callout).foregroundStyle(.secondary)
    }
}
