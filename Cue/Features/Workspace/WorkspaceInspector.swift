import SwiftUI

enum WorkspaceTool: String, CaseIterable, Identifiable {
    case simulator, changes, browser, files, artifacts, tasks
    var id: Self { self }

    var title: String {
        switch self {
        case .simulator: String(localized: "iOS Simulators")
        case .changes: String(localized: "Changes")
        case .browser: String(localized: "Browser")
        case .files: String(localized: "Files")
        case .artifacts: String(localized: "Shared files")
        case .tasks: String(localized: "Background tasks")
        }
    }

    var icon: String {
        switch self {
        case .simulator: "device-mobile"
        case .changes: "file-diff"
        case .browser: "world"
        case .files: "folder"
        case .artifacts: "box-multiple"
        case .tasks: "layers-intersect"
        }
    }
}

struct WorkspaceInspector: View {
    let headerHeight: CGFloat
    let project: Project?
    let messages: [Message]
    let work: ProjectWork
    @Binding var selection: String
    @Binding var fileURL: URL?
    @Binding var browserURL: URL?
    let minimizeSimulator: () -> Void
    let toggleExpanded: () -> Void
    let isExpanded: Bool
    let closePanel: () -> Void

    @SceneStorage("mail.panel.openTools") private var storedTabs = ""
    @State private var changes: SessionGitSummary?
    @State private var hasLoadedBrowser = false
    @State private var fileRequest: (url: URL?, revision: Int) = (nil, 0)
    @Namespace private var chooserFocus
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var tabs: [WorkspaceTool] {
        storedTabs.split(separator: ",").compactMap { WorkspaceTool(rawValue: String($0)) }
    }

    private var selectedTool: WorkspaceTool? { WorkspaceTool(rawValue: selection) }

    var body: some View {
        VStack(spacing: 0) {
            tabBar
            Divider()
            ZStack {
                if selectedTool == .browser || (hasLoadedBrowser && tabs.contains(.browser)) {
                    WorkspaceBrowser(requestedURL: $browserURL)
                        .animation(reduceMotion ? nil : CueMotion.feedback) { content in
                            content.opacity(selectedTool == .browser ? 1 : 0)
                        }
                        .allowsHitTesting(selectedTool == .browser)
                        .disabled(selectedTool != .browser)
                        .accessibilityHidden(selectedTool != .browser)
                        .onAppear { hasLoadedBrowser = true }
                }
                if let selectedTool {
                    toolContent(selectedTool)
                        .modifier(CueEntrance(enabled: selectedTool != .simulator && selectedTool != .browser,
                                              motion: CueMotion.feedback))
                        .id(selectedTool)
                } else {
                    chooser.modifier(CueEntrance(enabled: !tabs.isEmpty, motion: CueMotion.feedback))
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .onChange(of: selection, initial: true) {
            if let selectedTool { addTabIfNeeded(selectedTool) }
        }
        .onChange(of: fileURL, initial: true) {
            guard let fileURL else { return }
            fileRequest = (fileURL, fileRequest.revision + 1)
            self.fileURL = nil
        }
    }

    private var tabBar: some View {
        HStack(spacing: 4) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 3) {
                    tabButtons
                    addButton
                }
                .fixedSize()
                HStack(spacing: 3) {
                    HStack(spacing: 0) {
                        Menu {
                            Picker("Open tabs", selection: $selection) {
                                if selectedTool == nil { Text("Choose a tool").tag("") }
                                ForEach(tabs) { tab in
                                    Label(tab.title, tabler: tab.icon).tag(tab.rawValue)
                                }
                            }.pickerStyle(.inline)
                        } label: {
                            Label(selectedTool?.title ?? String(localized: "Open tabs"), tabler: selectedTool?.icon ?? "layers-intersect", size: 14)
                        }
                        .menuStyle(.borderlessButton)
                        .font(.callout).fixedSize().padding(.horizontal, 6)
                        .accessibilityLabel("Choose a tab")
                        .accessibilityValue(selectedTool?.title ?? String(localized: "No tab selected"))
                        .cueTooltip(String(localized: "Select an open tab"))
                        if let selectedTool { closeButton(selectedTool) }
                    }
                    .frame(minHeight: 26)
                    .background(ReviewColor.selected, in: RoundedRectangle(cornerRadius: 6))
                    addButton
                }
            }
            WindowHeader.dragArea
            if selectedTool == .simulator {
                toolbarButton("device-mobile", String(localized: "Minimize simulator in Session"), action: minimizeSimulator)
            }
            if selectedTool != nil || isExpanded {
                toolbarButton(isExpanded ? "arrows-minimize" : "arrows-maximize",
                              isExpanded ? String(localized: "Collapse tools panel") : String(localized: "Expand tools panel"),
                              action: toggleExpanded)
            }
            WindowPanelButton(title: String(localized: "Tools"), icon: "layout-sidebar-right", isOpen: true,
                              help: String(localized: "Hide tools"), action: closePanel)
        }
        .padding(.leading, isExpanded ? WindowHeader.windowControlsWidth : 5)
        .padding(.trailing, WindowHeader.trailingInset)
        .frame(height: headerHeight)
    }

    private var tabButtons: some View {
        ForEach(tabs) { tab in
            let selected = selectedTool == tab
            HStack(spacing: 0) {
                Button { selection = tab.rawValue } label: {
                    Label(tab.title, tabler: tab.icon, size: 14)
                        .lineLimit(1).fixedSize().padding(.leading, 8).padding(.trailing, 3)
                        .frame(minHeight: 26).contentShape(Rectangle())
                }
                .buttonStyle(WorkspaceRowStyle())
                .accessibilityAddTraits(selected ? .isSelected : [])
                .cueTooltip(tab.title)
                closeButton(tab)
            }
            .font(.callout)
            .foregroundStyle(selected ? ReviewColor.text : ReviewColor.muted)
            .background(selected ? ReviewColor.selected : .clear, in: RoundedRectangle(cornerRadius: 6))
            .animation(reduceMotion ? nil : CueMotion.feedback, value: selected)
            .id(tab)
        }
    }

    private func closeButton(_ tab: WorkspaceTool) -> some View {
        Button { close(tab) } label: {
            TablerIcon("x", size: 12).frame(width: 24, height: 24).contentShape(Rectangle())
        }
        .buttonStyle(WorkspaceRowStyle())
        .accessibilityLabel(String(localized: "Close tab \(tab.title)"))
        .cueTooltip(String(localized: "Close tab \(tab.title)"))
    }

    @ViewBuilder private var addButton: some View {
        if selectedTool != nil {
            toolbarButton("plus", String(localized: "Choose a tool")) { selection = "" }
        } else if tabs.isEmpty {
            Text("Tools").font(.headline).baselineOffset(WindowHeader.titleBaselineOffset)
                .padding(.leading, 9).accessibilityAddTraits(.isHeader)
        }
    }

    private func toolbarButton(_ icon: String, _ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            TablerIcon(icon, size: 15).frame(width: 26, height: 26).contentShape(Rectangle())
        }
        .buttonStyle(WorkspaceRowStyle())
        .foregroundStyle(ReviewColor.muted)
        .accessibilityLabel(title)
        .cueTooltip(title)
    }

    private var chooser: some View {
        GeometryReader { geometry in
            ScrollView {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(WorkspaceTool.allCases) { tool in
                        Button { select(tool) } label: {
                            HStack(spacing: 9) {
                                TablerIcon(tool.icon, size: 17).foregroundStyle(ReviewColor.body)
                                    .frame(width: 32, height: 32).background(ReviewColor.panel, in: RoundedRectangle(cornerRadius: 8))
                                Text(tool.title).fontWeight(.medium).foregroundStyle(ReviewColor.text)
                                Spacer(minLength: 0)
                                if tabs.contains(tool) {
                                    TablerIcon("layers-intersect", size: 14).foregroundStyle(ReviewColor.saffron)
                                        .accessibilityLabel("Tab open").cueTooltip(String(localized: "Tab open"))
                                }
                                if tool == .changes, let changes, changes.changedFiles > 0 {
                                    Text("+\(changes.added) −\(changes.removed)")
                                        .font(.callout.monospacedDigit()).foregroundStyle(ReviewColor.muted)
                                        .accessibilityLabel(String(localized: "\(changes.added) lines added, \(changes.removed) deleted"))
                                }
                            }
                            .padding(.horizontal, 10).frame(minHeight: 46).contentShape(Rectangle())
                        }
                        .buttonStyle(WorkspaceRowStyle())
                        .prefersDefaultFocus(tool == WorkspaceTool.allCases.first, in: chooserFocus)
                    }
                }
                .frame(maxWidth: 280)
                .padding(12)
                .frame(maxWidth: .infinity, minHeight: geometry.size.height)
            }
            .focusScope(chooserFocus)
            .task(id: project?.directory) {
                changes = nil
                guard let project, !project.isRecentWorkspace else { return }
                let summary = try? await SessionGitSummary.read(directory: project.directory)
                if !Task.isCancelled { changes = summary }
            }
        }
    }

    private func select(_ tool: WorkspaceTool) {
        addTabIfNeeded(tool)
        selection = tool.rawValue
    }

    private func addTabIfNeeded(_ tool: WorkspaceTool) {
        let current = tabs
        guard !current.contains(tool) else { return }
        storedTabs = (current + [tool]).map(\.rawValue).joined(separator: ",")
    }

    private func close(_ tool: WorkspaceTool) {
        var remaining = tabs
        guard let index = remaining.firstIndex(of: tool) else { return }
        remaining.remove(at: index)
        storedTabs = remaining.map(\.rawValue).joined(separator: ",")
        if selectedTool == tool {
            selection = remaining.dropFirst(index).first?.rawValue ?? remaining.last?.rawValue ?? ""
        }
        if tool == .browser { hasLoadedBrowser = false }
        if tool == .artifacts { fileRequest = (nil, 0) }
    }

    @ViewBuilder private func toolContent(_ tool: WorkspaceTool) -> some View {
        switch tool {
        case .simulator: SimulatorPreview(compact: false)
        case .browser: EmptyView()
        case .tasks: ScrollView { TasksInspector(project: project, work: work) }
        case .files, .changes, .artifacts:
            if let project {
                switch tool {
                case .files: WorkspaceFiles(directory: project.directory)
                case .changes: WorkspaceChanges(directory: project.directory)
                case .artifacts:
                    WorkspaceArtifacts(directory: project.directory, messages: messages, initialURL: fileRequest.url)
                        .id(fileRequest.revision)
                default: EmptyView()
                }
            } else {
                Label(String(localized: "Select a project."), tabler: "folder", size: 18).foregroundStyle(ReviewColor.muted).padding()
            }
        }
    }
}
