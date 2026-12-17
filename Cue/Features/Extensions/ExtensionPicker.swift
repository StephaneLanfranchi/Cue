import SwiftUI
import UniformTypeIdentifiers

struct MailExtension: Codable, Identifiable, Hashable, Sendable {
    let id, name, kind, scope, invocation, description, pluginID: String
    // Optional fields keep drafts saved by earlier versions readable.
    let source, path: String?
    let personalSkill: Bool?
    let enabled: Bool

    var catalogID: String { (source ?? "") + "/" + id }

    var canSelect: Bool { enabled && !invocation.isEmpty }
    var isUserAgentPlugin: Bool {
        kind == "plugin" && scope == "user" && (source == "Claude Code" || source == "Codex")
    }

    var typeName: String {
        switch kind {
        case "skill": String(localized: "Skill")
        case "command": String(localized: "Command")
        case "extension": String(localized: "IDE extension")
        default: String(localized: "Plugin")
        }
    }

    var symbol: String {
        switch kind {
        case "skill": "book"
        case "command": "terminal-2"
        default: "puzzle"
        }
    }

    var scopeName: String {
        switch scope {
        case "project", "repo": String(localized: "Project")
        case "local": String(localized: "Project · local")
        case "user": String(localized: "User")
        case "defaultProfile": String(localized: "Default profile")
        case "system": String(localized: "System")
        case "admin", "managed": String(localized: "Administrator")
        default: scope
        }
    }

    var subtitle: String {
        [source, typeName, scopeName, pluginID.isEmpty || kind == "extension" || kind == "plugin" ? nil : pluginID.split(separator: "@").first.map(String.init)]
            .compactMap { $0 }.joined(separator: " · ")
    }
}

enum ExtensionCatalog {
    static func load(agent: Agent, project: String) async throws -> [MailExtension] {
        guard let source = agent.skillSource else { return [] }
        return try await installed(source: source, project: project)
    }

    static func installed(source: String, project: String) async throws -> [MailExtension] {
        let data = try await run([source, project], failure: String(localized: "Couldn’t load the catalog for \(source)."))
        return try JSONDecoder().decode([MailExtension].self, from: data)
    }

    static func manage(_ action: String, source: String, value: String) async throws -> String {
        let data = try await run(["--manage", action, source, value], failure: String(localized: "Couldn’t finish the operation."))
        return try JSONDecoder().decode(String.self, from: data)
    }

    private static func run(_ arguments: [String], failure: String) async throws -> Data {
        try await Task.detached(priority: .userInitiated) {
            let process = Process()
            process.executableURL = try LocalMail.python.get()
            process.arguments = ["-IB", LocalMail.scripts.appending(path: "agents/extension_catalog.py").path] + arguments
            var environment = LocalMail.processEnvironment
            environment["PATH"] = LocalMail.executablePath
            process.environment = environment
            let output = Pipe()
            process.standardInput = FileHandle.nullDevice
            process.standardOutput = output
            process.standardError = FileHandle.nullDevice
            try process.run()
            let data = output.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            guard process.terminationStatus == 0 else {
                throw MailError((try? JSONDecoder().decode(String.self, from: data)) ?? failure)
            }
            return data
        }.value
    }
}

struct ExtensionPicker: View {
    let project: Project
    let recipients: [Agent]
    let initialAgent: Agent
    let onSelect: (Agent, MailExtension) -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var entries: [MailExtension] = []
    @State private var unavailable: [String] = []
    @State private var search = ""
    @FocusState private var searching: Bool
    @State private var source = ""
    @State private var kind = ""
    @State private var selectedID: String?
    @State private var loading = true
    @State private var revision = 0
    @State private var busy = false
    @State private var status: String?
    @State private var failure: String?
    @State private var removal: MailExtension?
    @State private var installingPlugin = false
    @State private var showsDiscoveryHelp = false

    private var sources: [String] { skillSources + ["Visual Studio Code", "Xcode"] }
    private let editorSources = ["Cursor", "Visual Studio Code"]
    private let skillSources = Agent.allCases.compactMap(\.skillSource)

    private var matches: [MailExtension] {
        entries.filter { item in
            (source.isEmpty || item.source == source) && (kind.isEmpty || item.kind == kind) &&
            (search.isEmpty || [item.name, item.pluginID, item.description, item.source ?? ""].contains {
                $0.localizedCaseInsensitiveContains(search)
            })
        }
    }

    private func recipient(for item: MailExtension) -> Agent? {
        recipients.first { Agent(displayName: item.source ?? "") == $0 && item.canSelect }
    }

    var body: some View {
        let results = matches
        let selected = results.first { $0.catalogID == selectedID }
        VStack(alignment: .leading, spacing: 12) {
            ZStack(alignment: .trailing) {
                Text("Installed extensions")
                    .font(.title2.weight(.semibold))
                    .accessibilityAddTraits(.isHeader)
                    .frame(maxWidth: .infinity)
                installMenu
            }
            CueSearchField(prompt: String(localized: "Search by name, source, or description"), text: $search, focus: $searching)
            HStack {
                Picker("Source", selection: $source) {
                    Text("All sources").tag("")
                    ForEach(sources, id: \.self) { AgentIdentityLabel(source: $0).tag($0) }
                }
                Picker("Type", selection: $kind) {
                    Text("All types").tag("")
                    Text("Skills").tag("skill")
                    Text("Plugins").tag("plugin")
                    Text("Commands").tag("command")
                    Text("IDE extensions").tag("extension")
                }
                Button { revision += 1 } label: { TablerIcon("refresh", size: 15).frame(width: 26, height: 26) }
                    .buttonStyle(WorkspaceRowStyle())
                    .cueTooltip(String(localized: "Refresh catalog")).accessibilityLabel("Refresh catalog").disabled(loading || busy)
            }
            if !unreadSources.isEmpty && !results.isEmpty {
                Label(readFailure, tabler: "alert-triangle", size: 14)
                    .font(.callout).foregroundStyle(ReviewColor.muted)
            }
            GeometryReader { area in
                let split = !results.isEmpty && (area.size.width >= 580 || area.size.height < 270)
                let layout = split ? AnyLayout(HStackLayout(spacing: 16)) : AnyLayout(VStackLayout(spacing: 10))
                layout {
                    catalog(results)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                    if split || selected != nil {
                        VStack(alignment: .leading, spacing: 12) {
                            if let selected {
                                ViewThatFits(in: .vertical) {
                                    details(selected).fixedSize(horizontal: false, vertical: true)
                                    ScrollView { details(selected).padding(.trailing, 6) }
                                }
                                .id(selected.catalogID)
                                .transition(.opacity)
                                detailActions(selected)
                            } else {
                                Label(String(localized: "Select an extension to see its details."), tabler: "puzzle", size: 16)
                                    .font(.callout).foregroundStyle(ReviewColor.muted)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                        .animation(reduceMotion ? nil : CueMotion.feedback, value: selected?.catalogID)
                        .frame(width: split ? area.size.width * 0.48 : nil,
                               height: split ? nil : area.size.height * 0.45)
                    }
                }
            }
            if let status { Text(status).font(.callout).foregroundStyle(ReviewColor.body) }
            HStack {
                Button("Close") { dismiss() }.keyboardShortcut(.cancelAction)
                if recipients.contains(where: { $0 == .claude || $0 == .codex }) {
                    Button { showsDiscoveryHelp.toggle() } label: {
                        TablerIcon("info-circle", size: 16).frame(width: 26, height: 26)
                    }
                    .buttonStyle(WorkspaceRowStyle()).foregroundStyle(ReviewColor.muted)
                    .cueTooltip(String(localized: "How agents use skills")).accessibilityLabel("How agents use skills")
                    .popover(isPresented: $showsDiscoveryHelp) {
                        Text("Agents can discover skills in their environment even when you haven’t attached a skill. Cue shows the reads and invocations they report.")
                            .font(.callout).frame(width: 270).padding()
                    }
                }
                if loading ? !results.isEmpty : busy {
                    if reduceMotion {
                        Label(String(localized: "Operation in progress"), tabler: "clock", size: 14)
                            .font(.callout).foregroundStyle(ReviewColor.muted)
                    } else {
                        ProgressView().controlSize(.small).accessibilityLabel("Operation in progress")
                    }
                }
                Spacer()
                Button("Add to message") {
                    if let selected, let target = recipient(for: selected) { onSelect(target, selected); dismiss() }
                }.buttonStyle(CuePrimaryAction()).keyboardShortcut(.defaultAction).disabled(selected.flatMap { recipient(for: $0) } == nil || busy)
            }
        }
        .padding(20).frame(minWidth: 510, idealWidth: 730, maxWidth: 840,
                           minHeight: 420, idealHeight: 530, maxHeight: 700)
        .foregroundStyle(ReviewColor.text).background(ReviewColor.panel)
        .cueTooltips()
        .task(id: revision) { await reload() }
        .sheet(isPresented: $installingPlugin) {
            MarketplacePluginForm(initialAgent: source == "Codex" || (source.isEmpty && initialAgent == .codex) ? .codex : .claude) { target, selector in
                installingPlugin = false
                operate {
                    _ = try await ExtensionCatalog.manage("install-plugin", source: target.rawValue, value: selector)
                    source = target.rawValue
                    kind = "plugin"
                    search = selector
                    status = String(localized: "Plugin installed for this user in \(target.rawValue).")
                    revision += 1
                }
            }
        }
        .alert("Operation failed", isPresented: Binding(get: { failure != nil }, set: { if !$0 { failure = nil } })) {
            Button("Close") { failure = nil }
        } message: { Text(failure ?? "") }
        .alert("Remove this installation?", isPresented: Binding(get: { removal != nil }, set: { if !$0 { removal = nil } }),
               presenting: removal) { item in
            Button("Cancel", role: .cancel) {}
            Button(item.personalSkill == true ? String(localized: "Move to Trash") : String(localized: "Uninstall"), role: .destructive) {
                operate { try await remove(item) }
            }
        } message: { item in
            if item.personalSkill == true {
                Text(String(localized: "The folder for “\(item.name)” and all its contents will move to the Trash."))
            } else if item.isUserAgentPlugin {
                Text(String(localized: "The plugin \(item.pluginID) will be removed from this user’s installations in \(item.source ?? "")."))
            } else {
                Text(String(localized: "“\(item.name)” will be uninstalled from the default profile in \(item.source ?? "")."))
            }
        }
    }

    private var installMenu: some View {
        Menu("Install…") {
            Button("Plugin from a marketplace…") { installingPlugin = true }
            Menu("Skill from a folder…") {
                ForEach(skillSources, id: \.self) { target in
                    Button { chooseInstallation(source: target, skill: true) } label: { AgentIdentityLabel(source: target) }
                }
            }
            Menu("Extension from a VSIX file…") {
                ForEach(editorSources, id: \.self) { target in
                    Button { chooseInstallation(source: target, skill: false) } label: { AgentIdentityLabel(source: target) }
                }
            }
        }.fixedSize().disabled(busy)
    }

    private var hasFilters: Bool { !search.isEmpty || !source.isEmpty || !kind.isEmpty }

    private var unreadSources: [String] {
        unavailable.filter { source.isEmpty || $0 == source }.sorted()
    }

    private var readFailure: String {
        String(localized: "Couldn’t load items from \(unreadSources.joined(separator: ", ")).")
    }

    @ViewBuilder private func catalog(_ results: [MailExtension]) -> some View {
        if results.isEmpty {
            if loading {
                if reduceMotion {
                    Label(String(localized: "Loading extensions…"), tabler: "clock")
                } else {
                    ProgressView("Loading extensions…")
                }
            } else if !unreadSources.isEmpty {
                ContentUnavailableView {
                    Label(String(localized: "Catalog unavailable"), tabler: "alert-triangle", size: 30)
                } description: {
                    Text(readFailure)
                } actions: {
                    Button("Try again") { revision += 1 }.disabled(busy)
                }
            } else if hasFilters {
                ContentUnavailableView {
                    Label(String(localized: "No matches"), tabler: "search", size: 30)
                } description: {
                    Text("No extensions match the selected filters.")
                } actions: {
                    Button("Clear filters") {
                        search = ""
                        source = ""
                        kind = ""
                    }
                }
            } else {
                ContentUnavailableView {
                    Label(String(localized: "No extensions installed"), tabler: "puzzle", size: 30)
                } description: {
                    Text("Use the Install menu to add an extension.")
                }
            }
        } else {
            List(results, id: \.catalogID, selection: $selectedID) { item in
                HStack(spacing: 9) {
                    if let source = item.source.flatMap(Agent.init(displayName:)) {
                        AgentMark(agent: source)
                    } else {
                        TablerIcon(item.symbol).foregroundStyle(ReviewColor.muted).accessibilityHidden(true)
                    }
                    VStack(alignment: .leading, spacing: 3) {
                        Text(item.name).fontWeight(.medium).lineLimit(2).cueTooltip(item.name)
                        Text([item.source, item.typeName].compactMap { $0 }.joined(separator: " · "))
                            .font(.callout).foregroundStyle(ReviewColor.muted).lineLimit(1).cueTooltip(item.subtitle)
                    }
                    Spacer(minLength: 0)
                    if !item.enabled { Text("Unavailable").font(.callout) }
                }.padding(.vertical, 3).tag(item.catalogID)
            }.listStyle(.inset)
            .scrollContentBackground(.hidden)
            .background(ReviewColor.list, in: RoundedRectangle(cornerRadius: CueMetrics.panelRadius))
        }
    }

    private func details(_ item: MailExtension) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(alignment: .firstTextBaseline, spacing: 7) {
                if let agent = item.source.flatMap(Agent.init(displayName:)) { AgentIcon(agent, size: 17) }
                Text(verbatim: item.name)
                    .font(.title3.weight(.semibold)).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
            }
            Text(item.subtitle).font(.callout).foregroundStyle(ReviewColor.muted)
            if item.canSelect, let name = item.source, let agent = Agent(displayName: name), !recipients.contains(agent) {
                Label(String(localized: "Mention @\(agent.mention) to use this extension."), tabler: "info-circle", size: 14)
                    .font(.callout).foregroundStyle(ReviewColor.saffron)
            } else if recipient(for: item) == nil && !item.isUserAgentPlugin {
                Text(item.kind == "extension" ? String(localized: "Managed by the editor’s default profile.") :
                     item.personalSkill == true ? String(localized: "Personal skill.") :
                     String(localized: "Managed in \(item.source ?? String(localized: "the original app"))."))
                    .font(.callout).foregroundStyle(ReviewColor.muted)
            }
            if !item.description.isEmpty {
                Text(item.description).font(.body).lineSpacing(3).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
            }
            if recipient(for: item) != nil {
                Text(verbatim: item.invocation).font(.callout.monospaced())
                    .foregroundStyle(ReviewColor.muted).textSelection(.enabled)
            }
            if item.isUserAgentPlugin {
                Text(verbatim: item.pluginID).font(.callout.monospaced())
                    .foregroundStyle(ReviewColor.muted).textSelection(.enabled)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func detailActions(_ item: MailExtension) -> some View {
        ViewThatFits(in: .horizontal) {
            HStack { actions(item) }
            Menu("Actions") { actions(item) }.fixedSize()
        }.controlSize(.small).disabled(busy)
    }

    @ViewBuilder private func actions(_ item: MailExtension) -> some View {
        if let path = item.path, path.hasPrefix("/") {
            Button("Show in Finder") {
                NSWorkspace.shared.activateFileViewerSelecting([URL(filePath: path)])
            }
        }
        if item.personalSkill == true {
            Button("Edit in TextEdit") { operate { try await edit(item) } }
        }
        if item.personalSkill == true || item.kind == "extension" || item.isUserAgentPlugin {
            Button(item.personalSkill == true ? String(localized: "Move to Trash…") : String(localized: "Uninstall…"),
                   role: .destructive) { removal = item }
        }
        if item.kind == "plugin" && entries.contains(where: {
            $0.source == item.source && $0.pluginID == item.pluginID && $0.kind != "plugin"
        }) {
            Button("View contents") {
                source = item.source ?? ""
                kind = ""
                search = item.pluginID
                selectedID = nil
            }
        }
    }

    private func reload() async {
        loading = true
        entries = []
        unavailable = []
        let directory = project.directory
        await withTaskGroup(of: (String, [MailExtension]?).self) { group in
            for name in sources {
                group.addTask { (name, try? await ExtensionCatalog.installed(source: name, project: directory)) }
            }
            for await (name, items) in group {
                guard !Task.isCancelled else { continue }
                if let items {
                    entries += items
                    entries.sort { lhs, rhs in
                        let order = lhs.name.localizedCaseInsensitiveCompare(rhs.name)
                        if order != .orderedSame { return order == .orderedAscending }
                        if lhs.source == rhs.source { return lhs.id < rhs.id }
                        if lhs.source == initialAgent.skillSource { return true }
                        if rhs.source == initialAgent.skillSource { return false }
                        return (lhs.source ?? "") < (rhs.source ?? "")
                    }
                } else { unavailable.append(name) }
            }
        }
        if !Task.isCancelled { loading = false }
    }

    private func chooseInstallation(source target: String, skill: Bool) {
        let panel = NSOpenPanel()
        panel.title = skill ? String(localized: "Install a skill in \(target)") : String(localized: "Install an extension in \(target)")
        panel.canChooseDirectories = skill
        panel.canChooseFiles = !skill
        if !skill { panel.allowedContentTypes = [UTType(filenameExtension: "vsix") ?? .data] }
        panel.prompt = String(localized: "Install")
        guard panel.runModal() == .OK, let url = panel.url else { return }
        operate {
            _ = try await ExtensionCatalog.manage(skill ? "import-skill" : "install-vsix", source: target, value: url.path)
            source = target
            kind = skill ? "skill" : "extension"
            search = ""
            status = String(localized: "Installation completed in \(target).")
            revision += 1
        }
    }

    private func operate(_ work: @escaping @MainActor () async throws -> Void) {
        guard !busy else { return }
        busy = true
        status = nil
        Task { @MainActor in
            defer { busy = false }
            do { try await work() } catch { failure = error.localizedDescription }
        }
    }

    private func skillFile(_ item: MailExtension) async throws -> URL {
        let path = try await ExtensionCatalog.manage("skill-file", source: item.source ?? "", value: item.path ?? "")
        return URL(filePath: path)
    }

    private func edit(_ item: MailExtension) async throws {
        let file = try await skillFile(item)
        guard let editor = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.TextEdit") else {
            throw MailError(String(localized: "Couldn’t find TextEdit."))
        }
        _ = try await NSWorkspace.shared.open([file], withApplicationAt: editor, configuration: .init())
    }

    private func remove(_ item: MailExtension) async throws {
        if item.personalSkill == true {
            let folder = try await skillFile(item).deletingLastPathComponent()
            try FileManager.default.trashItem(at: folder, resultingItemURL: nil)
            status = String(localized: "The folder for “\(item.name)” was moved to the Trash.")
        } else {
            let action = item.isUserAgentPlugin ? "remove-plugin" : "uninstall"
            _ = try await ExtensionCatalog.manage(action, source: item.source ?? "", value: item.pluginID)
            status = String(localized: "“\(item.name)” was uninstalled.")
        }
        selectedID = nil
        revision += 1
    }
}

private struct MarketplacePluginForm: View {
    @Environment(\.dismiss) private var dismiss
    @State private var agent: Agent
    @State private var selector = ""
    let onInstall: (Agent, String) -> Void

    init(initialAgent: Agent, onInstall: @escaping (Agent, String) -> Void) {
        _agent = State(initialValue: initialAgent)
        self.onInstall = onInstall
    }

    private var identifier: String { selector.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var valid: Bool {
        identifier.range(of: #"^[A-Za-z0-9][A-Za-z0-9_.-]{0,127}@[A-Za-z0-9][A-Za-z0-9_.-]{0,127}$"#,
                         options: .regularExpression) != nil
    }

    private var formatHint: String {
        if identifier.isEmpty || valid { return String(localized: "Required format: plugin@marketplace.") }
        if !identifier.contains("@") || identifier.hasSuffix("@") {
            return String(localized: "Add the marketplace name: plugin@marketplace.")
        }
        if identifier.hasPrefix("@") { return String(localized: "Add the plugin name before the at sign.") }
        return String(localized: "Format: plugin@marketplace. Start each name with A–Z, a–z, or 0–9. You can then use periods, hyphens, and underscores (up to 128 characters per name).")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            Text("Install a plugin").font(.title2.weight(.semibold)).accessibilityAddTraits(.isHeader)
            Picker("Agent", selection: $agent) {
                ForEach(Agent.collaborators) { AgentIdentityLabel($0).tag($0) }
            }.pickerStyle(.menu)
            VStack(alignment: .leading, spacing: 5) {
                Text("Plugin identifier").font(.callout.weight(.medium))
                TextField("plugin@marketplace", text: $selector).textFieldStyle(.roundedBorder)
                    .accessibilityLabel("Plugin identifier in the format plugin at marketplace")
                    .accessibilityHint(formatHint)
                Text(formatHint).font(.callout).foregroundStyle(ReviewColor.body)
                    .fixedSize(horizontal: false, vertical: true)
                Text("Available to all projects for this user.")
                    .font(.callout).foregroundStyle(ReviewColor.muted)
            }
            HStack {
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Spacer()
                Button("Install for this user") { onInstall(agent, identifier) }
                    .keyboardShortcut(.defaultAction).disabled(!valid)
            }
        }.padding(20).frame(minWidth: 400).background(ReviewColor.panel)
    }
}
