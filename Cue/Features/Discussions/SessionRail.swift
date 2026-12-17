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
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            section(String(localized: "Environment")) {
                row("device-laptop", String(localized: "This Mac"))
                if let project {
                    Button { openTool(.files) } label: {
                        HStack(spacing: 9) {
                            TablerIcon("folder-open", size: 16).foregroundStyle(ReviewColor.muted)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(project.name).fontWeight(.medium).lineLimit(2).truncationMode(.middle)
                                if !project.isRecentWorkspace {
                                    Text((project.folderURL.deletingLastPathComponent().path as NSString).abbreviatingWithTildeInPath)
                                        .font(.callout).lineLimit(1).truncationMode(.middle).foregroundStyle(ReviewColor.muted)
                                }
                            }
                            Spacer(minLength: 0)
                            TablerIcon("chevron-right", size: 14).foregroundStyle(ReviewColor.muted)
                        }.padding(.vertical, 4)
                    }.cueTooltip(project.directory)
                    if let git { row("git-branch", git.branch) }
                }
            }
            if let discussionCaffeine {
                section(String(localized: "Conversation")) {
                    Toggle(isOn: discussionCaffeine) {
                        Text("Caffeine Mode").frame(maxWidth: .infinity, alignment: .leading)
                    }
                        .toggleStyle(.switch).controlSize(.small).tint(ReviewColor.saffron)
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
                            }.cueTooltip(file.path)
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
                                    TablerIcon("file-diff").foregroundStyle(ReviewColor.muted)
                                    Text("+\(git.added)").foregroundStyle(ReviewColor.green)
                                    Text("−\(git.removed)").foregroundStyle(.red)
                                    Spacer()
                                    Text(git.changedFiles == 1 ? String(localized: "1 file") : String(localized: "\(git.changedFiles) files"))
                                        .foregroundStyle(ReviewColor.muted)
                                }.monospacedDigit().frame(minHeight: 28).contentShape(Rectangle())
                            }.cueTooltip(String(localized: "Open the project diff. Line counts cover tracked files."))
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
                                        Text(verbatim: "localhost:\(port)").font(.callout.monospacedDigit()).foregroundStyle(ReviewColor.muted).fixedSize()
                                    }.contentShape(Rectangle())
                                }.cueTooltip(String(localized: "Open the configured address in your browser"))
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
            Text(title).font(.callout.weight(.semibold)).foregroundStyle(ReviewColor.muted).accessibilityAddTraits(.isHeader)
            content()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, 12)
        .overlay(alignment: .bottom) { ReviewColor.rule }
    }

    private func row(_ icon: String, _ title: String) -> some View {
        HStack(spacing: 9) {
            TablerIcon(icon, size: 16).foregroundStyle(ReviewColor.muted)
            Text(title).lineLimit(1).truncationMode(.middle)
        }.frame(minHeight: 28).contentShape(Rectangle())
    }

    private func note(_ text: String) -> some View {
        Text(text).font(.callout).foregroundStyle(ReviewColor.muted)
    }

    private func more(_ expanded: Binding<Bool>, total: Int) -> some View {
        Button(expanded.wrappedValue ? String(localized: "Show Less") : String(localized: "Show All (\(total))")) {
            withAnimation(reduceMotion ? nil : CueMotion.reveal) { expanded.wrappedValue.toggle() }
        }.font(.callout).foregroundStyle(ReviewColor.saffron)
    }
}
