import SwiftUI
import UserNotifications

enum AppTheme: String, CaseIterable {
    case automatic = "Auto"
    case light = "Clair"
    case dark = "Sombre"
    var title: String {
        switch self {
        case .automatic: String(localized: "Auto")
        case .light: String(localized: "Light")
        case .dark: String(localized: "Dark")
        }
    }
    static let key = "cue.appearance"

    @MainActor func apply() {
        switch self {
        case .automatic: NSApp.appearance = nil
        case .light: NSApp.appearance = NSAppearance(named: .aqua)
        case .dark: NSApp.appearance = NSAppearance(named: .darkAqua)
        }
    }
}

struct SettingsView: View {
    @Bindable var caffeine: CaffeineMode
    let inbox: Inbox
    @State private var showsArchives = false
    @State private var showsOtherAgents = false
    @Environment(\.openWindow) private var openWindow
    @AppStorage(AppTheme.key) private var theme: AppTheme = .automatic
    @State private var choices = ModelChoices.shared
    @State private var error: String?
    @State private var status = UNAuthorizationStatus.notDetermined

    private enum Page: CaseIterable {
        case general, agents, discussions

        var title: String {
            switch self {
            case .general: String(localized: "General")
            case .agents: String(localized: "Agents and models")
            case .discussions: String(localized: "Conversations")
            }
        }
        var icon: String {
            switch self {
            case .general: "settings"
            case .agents: "terminal-2"
            case .discussions: "messages"
            }
        }

        var subtitle: String {
            switch self {
            case .general: String(localized: "Appearance, sleep, and notifications on this Mac.")
            case .agents: String(localized: "Type @ in a message to choose an agent or change its model for that message.")
            case .discussions: String(localized: "Find conversations removed from the sidebar.")
            }
        }
    }

    @State private var page: Page = .agents
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        GeometryReader { geometry in
            let narrow = geometry.size.width < 530
            let layout = narrow ? AnyLayout(VStackLayout(spacing: 0)) : AnyLayout(HStackLayout(spacing: 0))
            layout {
                navigation(compact: narrow)
                    .frame(width: narrow ? nil : (geometry.size.width < 700 ? 165 : 215))
                    .background(colorScheme == .dark ? Color("ProjectSurface") : ReviewColor.list)
                Divider()
                ScrollView {
                    VStack(alignment: .leading, spacing: 0) {
                        Text(page.title)
                            .font(.system(size: 28, weight: .semibold)).tracking(-0.9)
                            .accessibilityAddTraits(.isHeader)
                        Text(subtitle).font(.system(size: 14)).foregroundStyle(ReviewColor.muted)
                            .padding(.top, 9).padding(.bottom, 31)
                        VStack(alignment: .leading, spacing: 25) {
                            switch page {
                            case .agents: agents
                            case .general: general
                            case .discussions: discussions
                            }
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, geometry.size.width < 700 ? 20 : 45)
                    .padding(.top, narrow ? 22 : 56).padding(.bottom, 38)
                }
                .id(page)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(colorScheme == .dark ? Color("DiscussionSurface") : ReviewColor.panel)
            }
        }
        .ignoresSafeArea(.container, edges: .top)
        .frame(minWidth: 420, idealWidth: 898, maxWidth: .infinity, minHeight: 420, idealHeight: 503, maxHeight: .infinity)
        .background(SettingsWindowChrome())
        .foregroundStyle(ReviewColor.text)
        .sheet(isPresented: $showsArchives) { ArchivedDiscussions(inbox: inbox) }
    }

    private var subtitle: String {
        guard page == .agents else { return page.subtitle }
        if choices.scanning { return String(localized: "Looking for installed agents…") }
        if choices.installed.isEmpty { return String(localized: "Install one of these command-line tools, sign in, then click Refresh.") }
        return page.subtitle
    }

    private func navigation(compact: Bool) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 9) {
                Image(nsImage: NSApp.applicationIconImage).resizable().frame(width: 30, height: 30)
                    .accessibilityHidden(true)
                Text("Settings").font(.system(size: 15, weight: .semibold))
            }
            .padding(.leading, 18).padding(.top, compact ? 35 : 59).padding(.bottom, compact ? 10 : 22)
            let links = compact ? AnyLayout(HStackLayout(spacing: 4)) : AnyLayout(VStackLayout(spacing: 4))
            links {
                ForEach(Page.allCases, id: \.self) { item in
                    let selected = item == page
                    Button { page = item } label: {
                        HStack(spacing: 10) {
                            if !compact {
                                TablerIcon(item.icon, size: 17)
                                    .foregroundStyle(selected ? ReviewColor.saffron : ReviewColor.body)
                            }
                            Text(item.title).fontWeight(selected ? .semibold : .regular)
                        }
                        .padding(.horizontal, 10).frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.vertical, 9)
                        .background(selected ? ReviewColor.selected : .clear, in: RoundedRectangle(cornerRadius: 6))
                    }
                    .buttonStyle(WorkspaceRowStyle())
                    .accessibilityAddTraits(selected ? .isSelected : [])
                }
            }
            .padding(.horizontal, 10)
            if compact { Color.clear.frame(height: 8) } else { Spacer(minLength: 0) }
        }
    }

    private var agents: some View {
        let showAll = choices.installed.isEmpty
        let visible = Agent.allCases.filter { showAll || choices.options[$0] != nil || choices.issues[$0] != nil }
        let otherAgents = Agent.allCases.filter { !visible.contains($0) }
        return Group {
            VStack(alignment: .leading, spacing: 0) {
                HStack {
                    Text("Default models").font(.headline).accessibilityAddTraits(.isHeader)
                    Spacer()
                    Button {
                        Task { await choices.refreshIfNeeded(force: true) }
                    } label: {
                        Label(String(localized: "Refresh"), tabler: "refresh", size: 14)
                            .padding(.horizontal, 6).frame(minHeight: 26)
                    }
                    .buttonStyle(WorkspaceRowStyle()).foregroundStyle(ReviewColor.body)
                    .disabled(choices.scanning).help(String(localized: "Refresh catalog"))
                }.padding(.bottom, 6)
                ForEach(visible) { agent in
                    ReviewColor.rule
                    agentRow(agent)
                }
                ReviewColor.rule
                if !otherAgents.isEmpty {
                    DisclosureGroup(isExpanded: $showsOtherAgents) {
                        ForEach(otherAgents) { agent in
                            agentRow(agent)
                        }
                    } label: {
                        Text(String(localized: "Other agents (\(otherAgents.count))"))
                            .font(.callout.weight(.medium)).foregroundStyle(ReviewColor.body)
                    }
                    .padding(.top, 12)
                }
                if choices.options[.claude] != nil, choices.values[Agent.claude.rawValue]?.contains("fable") == true {
                    Text("Fable may use credits depending on your subscription.")
                        .font(.callout).foregroundStyle(ReviewColor.saffron).padding(.top, 10)
                }
                if let error { Text(error).font(.callout).foregroundStyle(.red).padding(.top, 8) }
            }
            Button { openWindow(id: "consumption") } label: {
                HStack(spacing: 12) {
                    mark("chart-bar")
                    rowTitle(String(localized: "Usage"), note: String(localized: "View Claude Code and Codex usage history."))
                    Spacer()
                    TablerIcon("chevron-right")
                }.padding(.horizontal, 6).padding(.vertical, 8).frame(minHeight: 48)
            }.buttonStyle(WorkspaceRowStyle())
        }
    }

    private func agentRow(_ agent: Agent) -> some View {
        let detected = choices.options[agent] != nil
        return VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 12) {
                AgentMark(agent: agent)
                VStack(alignment: .leading, spacing: 2) {
                    Text(agent.rawValue).font(.system(.body, weight: .semibold))
                    Text(verbatim: detected ? "@" + agent.mention : agent.command)
                        .font(detected ? .callout : .callout.monospaced())
                        .foregroundStyle(ReviewColor.muted).textSelection(.enabled)
                }.accessibilityElement(children: .combine)
                Spacer(minLength: 0)
                if detected {
                    ModelSelector(agent: agent, choices: choices) { error = $0 }
                        .labelsHidden().frame(maxWidth: 180, alignment: .trailing)
                } else {
                    Text(choices.scanning ? String(localized: "Searching…") : String(localized: "Not detected"))
                        .font(.callout).foregroundStyle(ReviewColor.muted)
                }
            }
            if let issue = choices.issues[agent] {
                Label(issue, tabler: "alert-circle", size: 14)
                    .font(.callout).foregroundStyle(ReviewColor.saffron)
                    .fixedSize(horizontal: false, vertical: true).padding(.leading, 44).textSelection(.enabled)
            }
        }
        .padding(.vertical, 10)
    }

    private var general: some View {
        Group {
            section(String(localized: "Appearance")) {
                HStack {
                    Text("Cue theme")
                    Spacer()
                    Picker("Cue theme", selection: $theme) {
                        ForEach(AppTheme.allCases, id: \.self) { Text($0.title).tag($0) }
                    }.labelsHidden().pickerStyle(.segmented).fixedSize()
                        .onChange(of: theme) { _, choice in choice.apply() }
                }.frame(minHeight: 60)
            }
            section(String(localized: "Background")) {
                HStack(spacing: 12) {
                    rowTitle(String(localized: "Caffeine Mode"), note: String(localized: "Keep the display awake while Cue is open."))
                    Spacer()
                    Toggle("Caffeine Mode", isOn: $caffeine.isEnabled).labelsHidden()
                        .toggleStyle(.switch).tint(ReviewColor.saffron)
                }.frame(minHeight: 60)
                Divider()
                Text("To keep one conversation awake, turn on Caffeine in its Session panel.")
                    .font(.callout).foregroundStyle(ReviewColor.muted).padding(.top, 12)
                if let error = caffeine.error { Text(error).font(.callout).foregroundStyle(.red) }
            }
            section(String(localized: "macOS notifications")) {
                Button {
                    if let link = URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension") {
                        NSWorkspace.shared.open(link)
                    }
                } label: {
                    HStack(spacing: 10) {
                        Text("Agent questions and replies")
                        Spacer()
                        let authorized = status == .authorized || status == .provisional
                        TablerIcon(authorized ? "circle-check" : "circle", size: 14)
                            .foregroundStyle(authorized ? ReviewColor.green : ReviewColor.muted)
                        Text(authorized ? String(localized: "Allowed") : (status == .notDetermined ? String(localized: "Pending") : String(localized: "Disabled")))
                            .font(.callout).foregroundStyle(ReviewColor.muted)
                        TablerIcon("external-link", size: 16)
                    }.padding(.horizontal, 4).frame(minHeight: 61)
                }.buttonStyle(WorkspaceRowStyle()).help("Open macOS notification settings")
            }
            .task {
                while !Task.isCancelled {
                    status = await UNUserNotificationCenter.current().notificationSettings().authorizationStatus
                    do { try await Task.sleep(for: .seconds(3)) } catch { break }
                }
            }
        }
    }

    private var discussions: some View {
        section(String(localized: "Archives")) {
            Button { showsArchives = true } label: {
                HStack(spacing: 12) {
                    mark("archive")
                    Text("Archived conversations")
                    Spacer()
                    Text(inbox.conversations.filter { inbox.isArchived($0.id) }.count, format: .number)
                        .monospacedDigit().foregroundStyle(ReviewColor.muted)
                    TablerIcon("chevron-right")
                }.padding(.horizontal, 4).frame(minHeight: 61)
            }.buttonStyle(WorkspaceRowStyle())
        }
    }

    private func section<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(title).font(.headline).foregroundStyle(ReviewColor.body)
                .accessibilityAddTraits(.isHeader).padding(.bottom, 7)
            Divider()
            content()
        }
        .font(.system(size: 14))
    }

    private func mark(_ icon: String) -> some View {
        TablerIcon(icon, size: 19).foregroundStyle(ReviewColor.body)
            .frame(width: 33, height: 33)
            .background(ReviewColor.hover, in: RoundedRectangle(cornerRadius: 8))
    }

    private func rowTitle(_ title: String, note: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title).fontWeight(.medium)
            Text(note).font(.callout).foregroundStyle(ReviewColor.muted)
        }
    }
}

// The native Settings scene restores its own title and fixed window style on presentation.
private struct SettingsWindowChrome: NSViewRepresentable {
    final class WindowProbe: NSView {
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard let window else { return }
            Task { @MainActor [weak window] in
                guard let window else { return }
                window.titleVisibility = .hidden
                window.styleMask.insert(.resizable)
            }
        }
    }

    func makeNSView(context: Context) -> NSView { WindowProbe() }
    func updateNSView(_ nsView: NSView, context: Context) {}
}
