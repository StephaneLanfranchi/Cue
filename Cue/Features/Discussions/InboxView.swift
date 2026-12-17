import SwiftUI

private struct SidebarRowAppearance: ViewModifier {
    let selected: Bool
    let focused: Bool
    let location: Location
    @Binding var hovered: Location?

    func body(content: Content) -> some View {
        let over = hovered == location
        content
            .foregroundStyle(selected ? ReviewColor.text : ReviewColor.body)
            .padding(.leading, 2).padding(.trailing, 6)
            .frame(maxWidth: .infinity, minHeight: 31, alignment: .leading)
            .contentShape(Rectangle())
            .onHover { inside in
                if inside { hovered = location }
                else if hovered == location { hovered = nil }
            }
            .listRowInsets(EdgeInsets())
            .listRowBackground(
                ZStack(alignment: .leading) {
                    Color("ProjectSurface")
                    let shape = RoundedRectangle(cornerRadius: CueMetrics.rowRadius, style: .continuous)
                    shape
                        .fill(selected ? ReviewColor.selected : (over ? ReviewColor.hover : .clear))
                        .overlay {
                            if selected && focused { shape.strokeBorder(Color(nsColor: .keyboardFocusIndicatorColor)) }
                        }
                        .padding(.horizontal, 8).padding(.vertical, 2)
                }.accessibilityHidden(true)
            )
    }
}

/// Keep the entire name for accessibility while fading clipped text at the row edge.
private struct SidebarTitle: View {
    let title: String
    var showsEnding = false

    var body: some View {
        let label = Text(verbatim: title).lineLimit(1).fixedSize()
        ViewThatFits(in: .horizontal) {
            label
            if showsEnding {
                Text(verbatim: title).lineLimit(1).truncationMode(.middle)
            } else {
                Text(verbatim: title).lineLimit(1).hidden()
                    .overlay(alignment: .leading) { label }
                    .clipped()
                    .mask {
                        HStack(spacing: 0) {
                            Rectangle()
                            LinearGradient(colors: [.white, .clear], startPoint: .leading, endPoint: .trailing)
                                .frame(width: 14)
                        }
                    }
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(title)
    }
}

struct InboxView: View {
    @Bindable var inbox: Inbox
    let composition: ChatComposition
    @Binding var selection: Location?
    @State private var collapsed = Set<Int>()
    private var project: Project? { inbox.project(for: selection) }
    private var conversation: Conversation? { inbox.conversations.first { $0.id == selection } }
    @State private var search = ""
    @FocusState private var searching: Bool
    @FocusState private var sidebarFocused: Bool
    @State private var error: String?
    @State private var choosingFolder = false
    @Environment(\.openWindow) private var openWindow
    @State private var showingActivity = false
    @SceneStorage("mail.projects.visible") private var showsProjects = true
    @SceneStorage("mail.projects.width") private var projectWidth = 255.0
    @State private var resizeStart: CGFloat?
    @SceneStorage("mail.tools.visible") private var showsTools = false
    @SceneStorage("mail.tools.selected") private var selectedTool = ""
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var showsSession = false
    @State private var sessionContentHeight: CGFloat = 430
    @State private var toolsExpanded = false
    @State private var smallSimulator = false
    @State private var fileURL: URL?
    @State private var browserURL: URL?
    @State private var notices: [DiscussionChange] = []
    @State private var hoveredLocation: Location?
    @State private var batch = Set<Location>()
    @State private var renaming: Conversation?
    @State private var deleting: Set<Location>?
    @State private var removingProject: Project?
    @State private var newTitle = ""
    @Environment(\.controlActiveState) private var activeState
    @Environment(\.scenePhase) private var scenePhase
    @State private var work = ProjectWork()
    private var pins: Set<String> { composition.pins }

    private func togglePin(_ location: Location) {
        if !composition.pins.insert(location.pinKey).inserted { composition.pins.remove(location.pinKey) }
    }

    private func pinButton(_ location: Location) -> some View {
        let pinned = pins.contains(location.pinKey)
        return Button { togglePin(location) } label: {
            Label(pinned ? String(localized: "Unpin") : String(localized: "Pin"), image: pinned ? "tabler-pinned-off" : "tabler-pinned")
        }
    }

    private var orderedProjects: [Project] {
        let parts = Dictionary(grouping: inbox.projects) { pins.contains(Location.project($0.id).pinKey) }
        return (parts[true] ?? []) + (parts[false] ?? [])
    }

    private func orderedThreads(_ threads: [Conversation]) -> [Conversation] {
        threads.filter { pins.contains($0.id.pinKey) } + threads.filter { !pins.contains($0.id.pinKey) }
    }
    @FocusState private var writing: Bool
    @State private var composerShortcut: String?
    @State private var discussionToFocus: Location?
    @State private var firstSend: Location?

    private func newChat(in project: Project?) {
        guard let project else { choosingFolder = true; return }
        batch.removeAll()
        collapsed.remove(project.id)
        search = ""
        selection = .project(project.id)
        writing = true
    }

    private func openRecentDiscussion() {
        do {
            let location = try inbox.recentDiscussion(preferring: selection) { id in
                guard !composition.sending.contains(id) else { return false }
                guard let draft = composition.drafts[id] else { return true }
                return draft.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && draft.extensions.isEmpty && (draft.references ?? []).isEmpty
            }
            search = ""
            batch.removeAll()
            showsSession = false
            toolsExpanded = false
            discussionToFocus = location
            writing = selection == location
            selection = location
        } catch { self.error = error.localizedDescription }
    }

    var body: some View {
        GeometryReader { bounds in
            let topInset = bounds.safeAreaInsets.top
            let headerHeight = topInset > 0 ? topInset : WindowHeader.fallbackHeight
            let contentHeight = bounds.size.height + topInset - headerHeight
            let width = toolsExpanded ? bounds.size.width : min(660, max(320, bounds.size.width * 0.39))
            let panelMotion = reduceMotion ? nil : (showsTools ? CueMotion.panel : CueMotion.reveal)
            let liveSurface = selectedTool == WorkspaceTool.simulator.rawValue || selectedTool == WorkspaceTool.browser.rawValue
            let resizeMotion = reduceMotion || liveSurface ? nil : CueMotion.panel
            ZStack(alignment: .topTrailing) {
                conversationWindow(headerHeight: headerHeight)
                    .padding(.trailing, showsTools && !toolsExpanded ? width + 1 : 0)
                    .accessibilityHidden(showsTools && toolsExpanded)
                    .allowsHitTesting(!showsTools || !toolsExpanded)
                ZStack(alignment: .leading) {
                    if showsTools {
                        WorkspaceInspector(headerHeight: headerHeight, project: project,
                                           messages: conversation?.messages ?? [], work: work,
                                           selection: $selectedTool, fileURL: $fileURL, browserURL: $browserURL,
                                           minimizeSimulator: {
                                               smallSimulator = true
                                               showsTools = false
                                               showsSession = true
                                           }, toggleExpanded: { toolsExpanded.toggle() }, isExpanded: toolsExpanded,
                                           closePanel: toggleTools)
                            .id(project?.id)
                            .frame(width: width)
                            .scrollContentBackground(.hidden)
                            .background(Color("DiscussionSurface").ignoresSafeArea())
                            .overlay(alignment: .leading) { Rectangle().fill(.separator).frame(width: 1) }
                            .transition(.opacity)
                    }
                }
                .frame(width: showsTools ? width : 0, alignment: .leading)
                .clipped()
                .allowsHitTesting(showsTools)
                ZStack(alignment: .topTrailing) {
                    if showsSession {
                        Color.clear.contentShape(Rectangle()).onTapGesture { showsSession = false }
                            .padding(.top, headerHeight)
                            .accessibilityHidden(true)
                        sessionCard
                            .frame(width: min(320, bounds.size.width - 24), height: min(sessionContentHeight + 41, contentHeight - 16))
                            .transition(.asymmetric(insertion: .scale(scale: 0.985, anchor: .topTrailing).combined(with: .opacity),
                                                    removal: .opacity))
                            .padding(.top, headerHeight + 4)
                            .padding(.trailing, (showsTools && !toolsExpanded ? width : 0) + 9)
                    }
                }
                .allowsHitTesting(showsSession)
                .animation(reduceMotion ? nil : (showsSession ? CueMotion.reveal : CueMotion.dismiss), value: showsSession)
            }
            .background(Color("DiscussionSurface"))
            .cueTooltips()
            .ignoresSafeArea(.container, edges: .top)
            .animation(panelMotion, value: showsTools)
            .animation(resizeMotion, value: toolsExpanded)
        }
        // The system adds the compact toolbar to the minimum content height.
        .frame(minWidth: showsTools && !toolsExpanded ? 985 : 710, minHeight: 390)
        .environment(\.caffeineLocation, conversation?.id)
        .observingDiscussionPlan(project: project?.directory, thread: batch.isEmpty ? conversation?.messages.first?.thread : nil)
        .onChange(of: visibleDiscussion, initial: true) { _, value in inbox.visibleConversation = value }
        .onDisappear { inbox.visibleConversation = nil }
        .onChange(of: inbox.notificationDestination?.id) { _, id in
            if id != nil { revealNotification() }
        }
        .onChange(of: inbox.archivedNotification?.id) { _, id in
            if id != nil { revealNotification() }
        }
        .sheet(item: $inbox.archivedNotification) { target in
            ArchivedNotificationView(inbox: inbox, target: target)
        }
        .alert(String(localized: "Cue notification"), isPresented: Binding(get: { inbox.notificationError != nil }, set: {
            if !$0 { inbox.notificationError = nil }
        })) {
            Button(String(localized: "Close")) { inbox.notificationError = nil }
        } message: { Text(inbox.notificationError ?? "") }
        .onKeyPress(keys: ["f"], phases: .down) { event in
            guard event.modifiers == .command, !toolsExpanded else { return .ignored }
            showsProjects = true
            Task { @MainActor in searching = true }
            return .handled
        }
    }

    private func openTool(_ tool: WorkspaceTool) {
        selectedTool = tool.rawValue
        showsSession = false
        showsTools = true
    }

    private var discussionCaffeine: Binding<Bool>? {
        guard batch.isEmpty, let id = conversation?.id else { return nil }
        return Binding(get: { inbox.usesCaffeine(id) }, set: { inbox.setCaffeine($0, for: id) })
    }

    private var sessionCard: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text(String(localized: "Session")).font(.headline)
                Spacer()
                Button { showsSession = false } label: { TablerIcon("x", size: 15).frame(width: 26, height: 26) }
                    .buttonStyle(WorkspaceRowStyle()).cueTooltip(String(localized: "Close Session"))
                    .accessibilityLabel(String(localized: "Close Session")).keyboardShortcut(.cancelAction)
            }.padding(.horizontal, 16).frame(height: 40)
            Divider()
            ScrollView {
                VStack(spacing: 0) {
                    SessionRail(project: project, messages: conversation?.messages ?? [],
                                discussionCaffeine: discussionCaffeine,
                                openTool: openTool, openFile: { url in
                                    fileURL = url
                                    openTool(.artifacts)
                                }, openServer: { url in
                                    browserURL = url
                                    openTool(.browser)
                                }).id(selection)
                    if smallSimulator {
                        HStack {
                            Text(String(localized: "iOS Simulator")).font(.headline)
                            Spacer()
                            Button { smallSimulator = false; openTool(.simulator) } label: { TablerIcon("arrows-maximize", size: 15).frame(width: 26, height: 26) }
                                .accessibilityLabel("Enlarge Simulator").cueTooltip(String(localized: "Enlarge Simulator"))
                            Button { smallSimulator = false } label: { TablerIcon("x", size: 15).frame(width: 26, height: 26) }
                                .accessibilityLabel("Close Preview").cueTooltip(String(localized: "Close Preview"))
                        }.buttonStyle(WorkspaceRowStyle()).padding(.top, 12)
                        SimulatorPreview(compact: true).frame(height: 200)
                    }
                }.padding(.horizontal, 15)
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { sessionContentHeight = $0 }
            }.scrollBounceBehavior(.basedOnSize)
        }
        .id(project?.id)
        .foregroundStyle(ReviewColor.text)
        .cuePanel()
        .shadow(color: .black.opacity(0.22), radius: 12, y: 5)
    }

    private var activityProject: Project? {
        let showingProjectTasks = showsTools && selectedTool == WorkspaceTool.tasks.rawValue
        return showingProjectTasks || showingActivity ? project : nil
    }

    private var discussionTitle: String {
        conversation.map { inbox.title(for: $0) } ?? (project == nil ? "Cue" : String(localized: "New Conversation"))
    }

    private func conversationWindow(headerHeight: CGFloat) -> some View {
        HStack(spacing: 0) {
            ZStack(alignment: .leading) {
                if showsProjects {
                    VStack(alignment: .leading, spacing: 0) {
                        WindowHeader.dragArea
                            .padding(.leading, WindowHeader.windowControlsWidth)
                            .frame(height: headerHeight)
                        Divider()
                        searchField.padding(.top, 8)
                        Button { choosingFolder = true } label: {
                            sidebarLabel(String(localized: "Add Project…"), icon: "folder-plus")
                        }.buttonStyle(WorkspaceRowStyle()).padding(.horizontal, 8).padding(.top, 4)
                        Button { openRecentDiscussion() } label: {
                            sidebarLabel(String(localized: "New Conversation"), icon: "edit")
                        }.buttonStyle(WorkspaceRowStyle()).padding(.horizontal, 8).keyboardShortcut("n").padding(.bottom, 4)
                        projectNavigation
                    }
                    .frame(width: projectWidth)
                    .background(Color("ProjectSurface").ignoresSafeArea())
                    .transition(.offset(x: -12).combined(with: .opacity))
                }
            }
            .frame(width: showsProjects ? projectWidth : 0, alignment: .leading)
            .frame(maxHeight: .infinity)
            .clipped()
            if showsProjects {
                Divider().overlay {
                    Color.clear.frame(width: 6).contentShape(Rectangle())
                        .gesture(DragGesture(minimumDistance: 2, coordinateSpace: .global)
                            .onChanged { drag in
                                let start = resizeStart ?? projectWidth
                                resizeStart = start
                                projectWidth = min(370, max(205, start + drag.translation.width))
                            }
                            .onEnded { _ in resizeStart = nil })
                }
                .accessibilityElement()
                .accessibilityLabel(String(localized: "Projects sidebar width"))
                .accessibilityAdjustableAction { direction in
                    switch direction {
                    case .increment: projectWidth = min(370, projectWidth + 16)
                    case .decrement: projectWidth = max(205, projectWidth - 16)
                    @unknown default: break
                    }
                }
            }
            VStack(spacing: 0) {
                discussionHeader.frame(height: headerHeight)
                Divider()
                if batch.count > 1 {
                    ContentUnavailableView {
                        Text(String(localized: "\(batch.count) conversations selected"))
                    } actions: {
                        HStack { batchActions(batch) }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if let project = project, let location = selection {
                    if let thread = conversation, !thread.messages.isEmpty {
                        Transcript(conversation: thread, project: project, mailbox: inbox.mailbox, inbox: inbox,
                                   firstSend: firstSend == thread.id) { id in
                            guard inbox.conversations.contains(where: { $0.id == id }) else {
                                error = String(localized: "The source conversation is unavailable in Cue.")
                                return
                            }
                            search = ""
                            selection = id
                        }
                        .modifier(CueEntrance(enabled: !sidebarFocused && firstSend != thread.id
                            && inbox.notificationDestination == nil, motion: CueMotion.dismiss))
                        .id(thread.id)
                        .onAppear { if firstSend == thread.id { firstSend = nil } }
                        DiscussionPlanFooter().id(thread.id)
                    } else {
                        NewConversationPrompt(project: project) { composerShortcut = $0 }
                            .disabled(composition.sending.contains(location))
                    }
                    composer(location, project)
                } else {
                    ContentUnavailableView {
                        Label(String(localized: "No Projects"), tabler: "folder", size: 40)
                    } actions: {
                        Button(String(localized: "Choose Folder…")) { choosingFolder = true }
                            .buttonStyle(CuePrimaryAction())
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                if let problem = inbox.problem {
                    Label(problem, tabler: "alert-triangle", size: 15).font(.callout).foregroundStyle(ReviewColor.saffron).padding(8)
                }
            }
            .frame(minWidth: 0, maxWidth: .infinity, maxHeight: .infinity)
            .background(Color("DiscussionSurface").ignoresSafeArea())
            .modifier(DiscussionFeedback(inbox: inbox, notices: $notices, deleting: $deleting,
                                         headerHeight: headerHeight + 1, didDelete: { batch.removeAll() }))
        }
        .overlay(alignment: .topLeading) {
            projectButton
                .frame(width: showsProjects ? projectWidth - WindowHeader.trailingInset : WindowHeader.windowControlsWidth + WindowPanelButton.width,
                       height: headerHeight, alignment: .trailing)
        }
        .sheet(isPresented: $showingActivity) {
            ActivityPanel(project: project, work: work, close: { showingActivity = false },
                          openQuestion: { inbox.reveal($0) })
                .frame(minWidth: 520, idealWidth: 790, minHeight: 470, idealHeight: 650)
        }
        .sheet(item: $renaming) { thread in
            VStack(alignment: .leading, spacing: 16) {
                Text(String(localized: "Rename Conversation")).font(.headline)
                TextField(String(localized: "Conversation title"), text: $newTitle)
                HStack {
                    Spacer()
                    Button(String(localized: "Cancel")) { renaming = nil }.keyboardShortcut(.cancelAction)
                    Button(String(localized: "Save")) {
                        inbox.rename(thread.id, to: newTitle)
                        renaming = nil
                    }.keyboardShortcut(.defaultAction)
                        .disabled(newTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }.padding(20).frame(width: 420)
        }
        .alert(String(localized: "Remove this project from Cue?"), isPresented: Binding(
            get: { removingProject != nil }, set: { if !$0 { removingProject = nil } }), presenting: removingProject) { project in
            Button(String(localized: "Cancel"), role: .cancel) {}
            Button(String(localized: "Remove from Cue"), role: .destructive) {
                batch.removeAll()
                inbox.hideProject(project)
            }
        } message: { project in
            Text(String(localized: "The “\(project.name)” folder and its files will stay on your Mac. Add the folder again to see its conversations."))
        }
        .fileImporter(isPresented: $choosingFolder, allowedContentTypes: [.folder]) { result in
            do {
                let folder = try result.get().resolvingSymlinksInPath()
                if let restored = inbox.restoreProject(at: folder) {
                    newChat(in: restored)
                    return
                }
                Task {
                    do {
                        try await inbox.mailbox.command("--add-project", values: ["project": folder.path])
                        await inbox.refresh()
                        newChat(in: inbox.restoreProject(at: folder) ?? inbox.projects.first { $0.folderURL.path == folder.path })
                    } catch { self.error = error.localizedDescription }
                }
            } catch { self.error = error.localizedDescription }
        }
        .alert("Cue", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
            Button(String(localized: "OK")) { error = nil }
        } message: { Text(error ?? "") }
        .task(id: activityProject?.directory) {
            await work.watch(activityProject)
        }
        .onChange(of: selection) { old, selected in
            batch.removeAll()
            if selected != firstSend { firstSend = nil }
            if inbox.notificationDestination?.location != selected { inbox.notificationDestination = nil }
            if let id = inbox.project(for: selected)?.id {
                collapsed.remove(id)
            }
            if old?.projectID != selected?.projectID { fileURL = nil; browserURL = nil }
            readVisibleConversation()
        }
        .onChange(of: conversation?.messages.last?.id) { _, _ in readVisibleConversation() }
        .onChange(of: activeState) { _, _ in readVisibleConversation() }
        .onChange(of: scenePhase) { _, _ in readVisibleConversation() }
        .onChange(of: toolsExpanded) { _, _ in readVisibleConversation() }
        .onChange(of: showsTools) { _, _ in readVisibleConversation() }
        .onChange(of: showsSession) { _, _ in readVisibleConversation() }
        .onChange(of: showingActivity) { _, _ in readVisibleConversation() }
        .onAppear { if conversation?.messages.isEmpty == true { writing = true } }
        .onChange(of: conversation?.id) { old, current in
            if let old, old == selection, current == nil { selection = inbox.parent(of: old) }
        }
        .onChange(of: project?.id) { old, current in
            if old != nil, current == nil { selection = nil }
        }
    }

    private func revealNotification() {
        showsSession = false
        toolsExpanded = false
        showingActivity = false
        batch.removeAll()
        search = ""
        renaming = nil
        deleting = nil
        choosingFolder = false
        removingProject = nil
        writing = false
    }

    private var visibleDiscussion: Location? {
        guard activeState == .key, scenePhase == .active, !showsSession, !(showsTools && toolsExpanded),
              !showingActivity, batch.isEmpty, renaming == nil, deleting == nil, !choosingFolder,
              removingProject == nil, inbox.archivedNotification == nil else { return nil }
        return conversation?.id
    }

    private func readVisibleConversation() {
        guard let id = visibleDiscussion else { return }
        inbox.markRead(id)
    }

    private var discussionHeader: some View {
        HStack(spacing: 6) {
            Text(batch.isEmpty ? discussionTitle : String(localized: "Conversations"))
                .font(.headline).baselineOffset(WindowHeader.titleBaselineOffset)
                .lineLimit(1).truncationMode(.tail)
                .accessibilityAddTraits(.isHeader).cueTooltip(batch.isEmpty ? discussionTitle : String(localized: "Selected conversations"))
            if batch.isEmpty, let thread = conversation {
                Menu { threadActions(thread) } label: { TablerIcon("chevron-down", size: 14) }
                    .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                    .cueTooltip(String(localized: "Conversation options")).accessibilityLabel(String(localized: "Conversation options"))
            }
            WindowHeader.dragArea
            WindowPanelButton(title: String(localized: "Session"), icon: "list-details", isOpen: showsSession,
                              help: showsSession ? String(localized: "Hide session details") : String(localized: "Show session details")) {
                showsSession.toggle()
            }
            if !showsTools {
                WindowPanelButton(title: String(localized: "Tools"), icon: "layout-sidebar-right", isOpen: false,
                                  help: String(localized: "Show tools"), action: toggleTools)
            }
        }
        .padding(.leading, showsProjects ? 16 : WindowHeader.windowControlsWidth + WindowPanelButton.width + 6)
        .padding(.trailing, WindowHeader.trailingInset)
    }

    private func toggleTools() {
        showsSession = false
        showsTools.toggle()
        if !showsTools { toolsExpanded = false }
    }

    private var projectButton: some View {
        WindowPanelButton(title: String(localized: "Projects sidebar"),
                          icon: showsProjects ? "layout-sidebar-left-collapse" : "layout-sidebar-left-expand",
                          isOpen: showsProjects,
                          help: showsProjects ? String(localized: "Hide projects sidebar") : String(localized: "Show projects sidebar")) {
            withAnimation(reduceMotion ? nil : CueMotion.panel) { showsProjects.toggle() }
        }
    }

    private var searchField: some View {
        CueSearchField(prompt: String(localized: "Search"), text: $search, focus: $searching)
            .padding(.horizontal, 12).padding(.bottom, 5)
    }

    private var projectNavigation: some View {
        let byProject = Dictionary(grouping: inbox.conversations.filter { !inbox.isArchived($0.id) }, by: \.id.projectID)
        let decisions = (byProject[selection?.projectID] ?? []).reduce(0) { $0 + $1.pendingDecisions }
        let projects = orderedProjects.compactMap { project -> (project: Project, threads: [Conversation])? in
            let threads = orderedThreads(byProject[project.id] ?? [])
            if search.isEmpty || project.name.localizedCaseInsensitiveContains(search) { return (project, threads) }
            let matching = threads.filter { inbox.title(for: $0).localizedCaseInsensitiveContains(search) }
            return matching.isEmpty ? nil : (project, matching)
        }
        let recent = orderedThreads(byProject[nil] ?? []).filter {
            search.isEmpty || inbox.title(for: $0).localizedCaseInsensitiveContains(search)
        }
        return VStack(alignment: .leading, spacing: 0) {
            List(selection: sidebarSelection) {
                if !projects.isEmpty {
                    Section(String(localized: "Projects")) {
                        ForEach(projects, id: \.project.id) { project, threads in
                            let expanded = !collapsed.contains(project.id) || !search.isEmpty
                            projectRow(project, expanded: expanded, hasUnread: !expanded && threads.contains { inbox.isUnread($0.id) },
                                       needsReply: !expanded && threads.contains { $0.pendingDecisions > 0 })
                            if expanded {
                                ForEach(threads) { threadRow($0) }
                            }
                        }
                    }
                }
                if !recent.isEmpty {
                    Section(String(localized: "Recent")) {
                        ForEach(recent) { threadRow($0) }
                    }
                }
                if !search.isEmpty && projects.isEmpty && recent.isEmpty {
                    Label(String(localized: "No projects or conversations match your search."), tabler: "search", size: 15)
                        .font(.callout).foregroundStyle(ReviewColor.muted)
                        .fixedSize(horizontal: false, vertical: true).padding(.vertical, 8)
                        .selectionDisabled()
                        .accessibilityLabel(String(localized: "No projects or conversations match your search."))
                }
            }.listStyle(.sidebar).scrollContentBackground(.hidden)
            .focused($sidebarFocused)
            .onChange(of: search) { batch.removeAll() }
            .onChange(of: collapsed) { batch.removeAll() }
            Divider()
            VStack(alignment: .leading, spacing: 0) {
                Button { showingActivity = true } label: {
                    sidebarLabel(String(localized: "Activity"), icon: "checklist", decisions: project == nil ? 0 : decisions)
                }
                Button { openWindow(id: "consumption") } label: { sidebarLabel(String(localized: "Usage"), icon: "chart-bar") }
                SettingsLink { sidebarLabel(String(localized: "Settings"), icon: "settings") }
            }.buttonStyle(WorkspaceRowStyle()).padding(.horizontal, 8).padding(.vertical, 6)
        }
    }

    private var sidebarSelection: Binding<Set<Location>> {
        Binding {
            batch.isEmpty ? Set([selection].compactMap { $0 }) : batch
        } set: { selection in
            let threads = selection.filter { if case .project = $0 { false } else { true } }
            if threads.count > 1 {
                batch = threads
            } else {
                batch.removeAll()
                self.selection = threads.first ?? selection.first
            }
        }
    }

    @ViewBuilder private func projectActions(_ project: Project) -> some View {
        Button { newChat(in: project) } label: { Label(String(localized: "New Conversation"), image: "tabler-edit") }
        pinButton(.project(project.id))
        Divider()
        Button { removingProject = project } label: { Label(String(localized: "Remove from Cue…"), image: "tabler-circle-x") }
    }

    @ViewBuilder private func batchActions(_ ids: Set<Location>) -> some View {
        Button {
            changeVisibility(of: ids, to: .archived)
        } label: { Label(String(localized: "Archive"), image: "tabler-archive") }
        Button(role: .destructive) { deleting = ids } label: { Label(String(localized: "Delete…"), image: "tabler-trash") }
    }

    private func changeVisibility(of ids: Set<Location>, to visibility: DiscussionVisibility) {
        if let change = inbox.changeVisibility(of: ids, to: visibility) { notices.append(change) }
        batch.removeAll()
    }

    private var unreadDot: some View {
        Circle().fill(Color.accentColor).frame(width: 7, height: 7)
            .accessibilityLabel(String(localized: "Unread messages"))
    }

    private func sidebarTitle<Actions: View>(_ title: String, weight: Font.Weight, location: Location,
                                            menuLabel: String, @ViewBuilder actions: @escaping () -> Actions) -> some View {
        let showMenu = hoveredLocation == location || (hoveredLocation == nil && sidebarFocused && selection == location && batch.isEmpty)
        return SidebarTitle(title: title)
            .fontWeight(weight)
            .frame(maxWidth: .infinity, alignment: .leading)
            .mask {
                HStack(spacing: 0) {
                    Rectangle()
                    LinearGradient(colors: [.white, showMenu ? .clear : .white],
                                   startPoint: .leading, endPoint: .trailing)
                        .frame(width: 18)
                    Rectangle().opacity(showMenu ? 0 : 1).frame(width: 26)
                }
            }
            .overlay(alignment: .trailing) {
                if showMenu {
                    Menu(content: actions) {
                        TablerIcon("dots", size: 16)
                            .frame(width: 24, height: 24).contentShape(Rectangle())
                    }
                    .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                    .accessibilityLabel(menuLabel)
                    .cueTooltip(menuLabel)
                }
            }
            .animation(reduceMotion ? nil : CueMotion.feedback, value: showMenu)
    }

    private var decisionIndicator: some View {
        TablerIcon("hand-stop", size: 15).foregroundStyle(ReviewColor.saffron)
            .accessibilityLabel("Awaiting a reply").cueTooltip(String(localized: "Awaiting a reply"))
    }

    private func projectRow(_ project: Project, expanded: Bool, hasUnread: Bool, needsReply: Bool) -> some View {
        let location = Location.project(project.id)
        let selected = batch.isEmpty && selection == location
        let disclosure = expanded ? String(localized: "Collapse \(project.name)") : String(localized: "Expand \(project.name)")
        return HStack(spacing: 6) {
            Button {
                if !collapsed.insert(project.id).inserted { collapsed.remove(project.id) }
            } label: {
                TablerIcon(expanded ? "folder-open" : "folder", size: 16)
                    .frame(width: 24, height: 24).contentShape(Rectangle())
            }
            .buttonStyle(WorkspaceRowStyle())
            .disabled(!search.isEmpty)
            .accessibilityLabel(disclosure).cueTooltip(disclosure)
            sidebarTitle(project.name, weight: .semibold, location: location,
                         menuLabel: String(localized: "Options for project \(project.name)")) { projectActions(project) }
            if hasUnread { unreadDot }
            if needsReply { decisionIndicator }
            if pins.contains(location.pinKey) { TablerIcon("pinned", size: 13).accessibilityLabel(String(localized: "Pinned")) }
        }
        .modifier(SidebarRowAppearance(selected: selected, focused: sidebarFocused, location: location, hovered: $hoveredLocation))
        .tag(location).cueTooltip(project.directory)
        .contextMenu { projectActions(project).labelStyle(.titleAndIcon) }
        .accessibilityActions { projectActions(project) }
    }

    private func threadRow(_ thread: Conversation) -> some View {
        let selected = batch.isEmpty ? selection == thread.id : batch.contains(thread.id)
        let active = batch.isEmpty && selected
        let unread = inbox.isUnread(thread.id)
        let title = inbox.title(for: thread)
        let pinned = pins.contains(thread.id.pinKey)
        let showsActions = hoveredLocation == thread.id || (hoveredLocation == nil && sidebarFocused && active)
        return HStack(spacing: 6) {
            SidebarTitle(title: inbox.sidebarTitle(for: thread), showsEnding: !search.isEmpty || (active && sidebarFocused))
                .fontWeight(unread ? .semibold : (active ? .medium : .regular))
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.leading, thread.id.projectID == nil ? 0 : 14)
            if unread { unreadDot.accessibilityHidden(true) }
            if pinned && !showsActions {
                TablerIcon("pinned", size: 13).accessibilityLabel(String(localized: "Pinned"))
            }
            if thread.pendingDecisions > 0 {
                decisionIndicator
            } else if thread.pending {
                TablerIcon("clock", size: 14).foregroundStyle(ReviewColor.muted).accessibilityLabel(String(localized: "Waiting"))
            }
            if selected && !batch.isEmpty {
                TablerIcon("check", size: 12).foregroundStyle(ReviewColor.saffron).accessibilityHidden(true)
            }
            if showsActions {
                HStack(spacing: 1) {
                    threadShortcut(pinned ? String(localized: "Unpin") : String(localized: "Pin"),
                                   icon: pinned ? "pinned-off" : "pinned") { togglePin(thread.id) }
                    threadShortcut(String(localized: "Archive"), icon: "archive") {
                        changeVisibility(of: [thread.id], to: .archived)
                    }
                }
            }
        }
        .modifier(SidebarRowAppearance(selected: selected, focused: sidebarFocused, location: thread.id, hovered: $hoveredLocation))
            .tag(thread.id).cueTooltip(title)
            .accessibilityValue(unread ? String(localized: "Unread") : String(localized: "Read"))
            .contextMenu { rowActions(thread).labelStyle(.titleAndIcon) }
            .accessibilityActions { rowActions(thread) }
    }

    private func threadShortcut(_ title: String, icon: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            TablerIcon(icon, size: 14).frame(width: 24, height: 24)
        }
        .buttonStyle(WorkspaceRowStyle())
        .accessibilityLabel(title).cueTooltip(title)
    }

    @ViewBuilder private func rowActions(_ thread: Conversation) -> some View {
        if batch.contains(thread.id) { batchActions(batch) }
        else { threadActions(thread) }
    }

    @ViewBuilder private func threadActions(_ thread: Conversation) -> some View {
        Button {
            newTitle = inbox.title(for: thread)
            renaming = thread
        } label: { Label(String(localized: "Rename…"), image: "tabler-edit") }
        pinButton(thread.id)
        let unread = inbox.isUnread(thread.id)
        Button {
            if unread { inbox.markRead(thread.id) }
            else {
                if selection == thread.id { selection = inbox.parent(of: thread.id) }
                inbox.markUnread(thread.id)
            }
        } label: { Label(unread ? String(localized: "Mark as Read") : String(localized: "Mark as Unread"), image: unread ? "tabler-mail-opened" : "tabler-mail") }
        let archived = inbox.isArchived(thread.id)
        Button {
            changeVisibility(of: [thread.id], to: archived ? .active : .archived)
        } label: {
            Label(archived ? String(localized: "Unarchive") : String(localized: "Archive"), image: archived ? "tabler-archive-off" : "tabler-archive")
        }
        Divider()
        Button(role: .destructive) { deleting = [thread.id] } label: { Label(String(localized: "Delete…"), image: "tabler-trash") }
    }

    private func sidebarLabel(_ title: String, icon: String, decisions: Int = 0) -> some View {
        HStack(spacing: 9) {
            TablerIcon(icon, size: 18).foregroundStyle(ReviewColor.muted).frame(width: 18)
            Text(title)
            if decisions > 0 {
                Spacer()
                Text(decisions.formatted()).font(.callout.weight(.semibold)).monospacedDigit()
                    .foregroundStyle(ReviewColor.saffron)
                    .accessibilityLabel(String(localized: "Awaiting a reply") + " · " + decisions.formatted())
            }
        }
        .padding(.vertical, 6).padding(.horizontal, 9)
        .frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
    }

    private func composer(_ location: Location, _ project: Project) -> some View {
        let lastAgent = conversation?.messages.last(where: { $0.fromUser })?.mode?.primary
        let draft = Binding<AddressedDraft>(
            get: { composition.drafts[location] ?? inbox.composerDraft(for: location, lastAgent: lastAgent) },
            set: { fresh in
                let previous = composition.drafts[location] ?? inbox.composerDraft(for: location, lastAgent: lastAgent)
                if fresh.agent != previous.agent { inbox.rememberRoute(fresh, in: location) }
                composition.failures[location] = nil
                composition.drafts[location] = fresh
            })
        return ChatComposer(draft: draft, project: project, inbox: inbox, location: location, messageIDs: conversation?.messages.map(\.id) ?? [],
                            sending: composition.sending.contains(location), focus: $writing, shortcut: $composerShortcut,
                            sendError: composition.failures[location]?.detail) {
            send(location, project, draft.wrappedValue)
        }
        .id(location)
        .task(id: location) {
            guard discussionToFocus == location else { return }
            await Task.yield()
            guard !Task.isCancelled, selection == location else { return }
            discussionToFocus = nil
            writing = true
        }
    }

    private func send(_ location: Location, _ project: Project, _ draft: AddressedDraft) {
        guard !composition.sending.contains(location) else { return }
        guard !draft.messageBody.isEmpty, !draft.obsoleteEnsemble,
              draft.recipients.allSatisfy(ModelChoices.shared.installed.contains) else { return }
        // Keep the original identity if the relay saved a message but confirmation was lost.
        let submission = composition.failures.removeValue(forKey: location)?.submission ?? UUID()
        let requestModels = draft.models(over: inbox.models(for: location))
        let thread: String
        let destination: Location
        switch location {
        case .project:
            thread = submission.uuidString
            destination = .thread(project.id, thread)
        case .thread(_, let id), .recent(let id):
            thread = id
            destination = location
        }
        // The first publication creates the transcript, so there is no previous row to compare.
        if conversation?.messages.isEmpty ?? true { firstSend = destination }
        composition.sending.insert(location)
        Task {
            defer { composition.sending.remove(location) }
            do {
                let route = draft.route
                let selected = try await ComposerToken.resolveSkills(in: draft, project: project)
                let extensions = Dictionary(uniqueKeysWithValues: selected.compactMap { agent, item -> (String, String)? in
                    guard draft.recipients.contains(agent) else { return nil }
                    return (agent.rawValue, item.id)
                })
                let modelsJSON = String(decoding: try JSONEncoder().encode(requestModels), as: UTF8.self)
                let extensionsJSON = String(decoding: try JSONEncoder().encode(extensions), as: UTF8.self)
                let references = (draft.references ?? []).map { reference in
                    var snapshot = reference
                    if let agent = reference.replyAgent { snapshot.replyModel = inbox.models(for: reference.id)[agent.rawValue] ?? "" }
                    return snapshot
                }
                guard references.allSatisfy({ ref in inbox.conversations.contains { $0.id == ref.id } }) else {
                    throw MailError(String(localized: "A referenced conversation was removed. Remove its reference before sending."))
                }
                guard references.compactMap(\.replyAgent).allSatisfy(ModelChoices.shared.installed.contains) else {
                    throw MailError(String(localized: "A requested agent in a referenced conversation is unavailable."))
                }
                let referenceJSON = String(decoding: try JSONEncoder().encode(references), as: UTF8.self)
                try await inbox.mailbox.command("--send-chat", values: ["project": project.directory, "thread": thread,
                    "originTitle": inbox.conversations.first(where: { $0.id == location }).map(inbox.title(for:)) ?? "",
                    "mode": route.rawValue, "submission": submission.uuidString,
                    "body": draft.messageBody, "models": modelsJSON, "extensions": extensionsJSON, "references": referenceJSON])
                let next = draft.nextDraft
                inbox.rememberRoute(next, in: location)
                if case .project = location {
                    inbox.moveComposerSettings(from: location, to: destination)
                    composition.drafts[location] = nil
                    composition.drafts[destination] = next
                } else {
                    composition.drafts[location] = next
                }
                await inbox.refresh()
                if selection == location {
                    if case .project = location { selection = destination }
                    writing = true
                }
            } catch {
                if firstSend == destination { firstSend = nil }
                composition.failures[location] = .init(submission: submission, detail: error.localizedDescription)
            }
        }
    }
}

struct NewConversationPrompt: View {
    let project: Project
    let insert: (String) -> Void

    var body: some View {
        ViewThatFits(in: .vertical) {
            VStack(spacing: 9) {
                TablerIcon("messages", size: 30).foregroundStyle(ReviewColor.saffron)
                Text("New Conversation").font(.title.weight(.semibold))
                    .foregroundStyle(ReviewColor.text).accessibilityAddTraits(.isHeader)
                if !project.isRecentWorkspace {
                    Text(project.name).font(.body).foregroundStyle(ReviewColor.body)
                        .lineLimit(1).truncationMode(.middle).cueTooltip(project.directory)
                }
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 18) { hints }
                    VStack(alignment: .leading, spacing: 6) { hints }
                }
                .padding(.top, 10)
            }
            Text("New Conversation").font(.headline).foregroundStyle(ReviewColor.text)
            Color.clear
        }
        .padding(.horizontal, 18)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    @ViewBuilder private var hints: some View {
        hint("@", String(localized: "Agent"), help: String(localized: "Mention an Agent"))
        hint("/", String(localized: "Skill"), help: String(localized: "Choose a skill"))
        hint("#", String(localized: "Conversation"), help: String(localized: "Reference a conversation"))
    }

    private func hint(_ key: String, _ label: String, help: String) -> some View {
        Button { insert(key) } label: {
            HStack(spacing: 6) {
                Text(verbatim: key).font(.body.monospaced().weight(.medium)).foregroundStyle(ReviewColor.body)
                    .frame(minWidth: 23, minHeight: 23)
                    .background(ReviewColor.button, in: RoundedRectangle(cornerRadius: 5))
                Text(label).font(.callout).foregroundStyle(ReviewColor.body)
            }.fixedSize().padding(4)
        }
        .buttonStyle(WorkspaceRowStyle()).cueTooltip(help)
        .accessibilityLabel(label).accessibilityHint(key)
    }
}
