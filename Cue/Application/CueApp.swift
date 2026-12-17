import SwiftUI
import UserNotifications
import AppKit

struct NotificationContext: Decodable {
    let project: Int
    let directory, thread: String
    let turn: String?

    @MainActor static func request(message: Int, agent: String, subject: String, context: Self?,
                                   inbox: Inbox) -> UNNotificationRequest {
        let content = UNMutableNotificationContent()
        content.title = context?.turn == nil ? String(localized: "Reply from \(agent)") : String(localized: "\(agent) is waiting for your choice")
        content.body = subject.replacingOccurrences(of: "^Re: ", with: "", options: .regularExpression)
        content.userInfo = ["message": message]
        if let context {
            let project = Project(id: context.project, directory: context.directory)
            let location: Location = project.isRecentWorkspace ? .recent(context.thread) : .thread(project.id, context.thread)
            let title = inbox.notificationTitle(for: location, fallback: content.body)
            content.body = project.name + " · " + title
            content.threadIdentifier = location.pinKey
            if let turn = context.turn { content.userInfo["turn"] = turn }
        }
        content.sound = .default
        let identifier = context?.turn.map { "cue-question-" + $0 } ?? "cue-message-\(message)"
        return UNNotificationRequest(identifier: identifier, content: content, trigger: nil)
    }
}

@main
enum EntryPoint {
    @MainActor static func main() {
        let args = Array(CommandLine.arguments.dropFirst())
        if args.first == "--notify", args.count == 4, let number = Int(args[1]) {
            // Older relays send the subject alone. Current relays also pipe the discussion identity.
            let data = isatty(STDIN_FILENO) == 0 ? FileHandle.standardInput.readDataToEndOfFile() : Data()
            Task { @MainActor in
                do {
                    let context = data.isEmpty ? nil : try JSONDecoder().decode(NotificationContext.self, from: data)
                    let center = UNUserNotificationCenter.current()
                    let status = await center.notificationSettings().authorizationStatus
                    guard [.authorized, .provisional].contains(status) else {
                        print("permission \(status.rawValue)"); exit(0)
                    }
                    let request = NotificationContext.request(message: number, agent: args[2], subject: args[3],
                                                              context: context, inbox: Inbox())
                    try await center.add(request)
                    print("submitted"); exit(0)
                } catch {
                    fputs(error.localizedDescription, stderr); exit(1)
                }
            }
            dispatchMain()
        }
        CueApp.main()
    }
}

struct CueApp: App {
    @NSApplicationDelegateAdaptor(CueAppDelegate.self) private var delegate
    @Environment(\.openWindow) private var openWindow

    var body: some Scene {
        Window("Cue", id: "inbox") {
            @Bindable var inbox = delegate.inbox
            InboxView(inbox: inbox, composition: delegate.composition, selection: $inbox.selected)
                .environment(delegate.caffeine)
                // Keep the native window controls on the compact toolbar axis.
                .toolbar { ToolbarItem(placement: .principal) { Spacer() } }
                .toolbarBackgroundVisibility(.hidden, for: .windowToolbar)
                .toolbarVisibility(.visible, for: .windowToolbar)
                .onAppear { delegate.showInbox = { openWindow(id: "inbox") } }
                .task {
                    let center = UNUserNotificationCenter.current()
                    if await center.notificationSettings().authorizationStatus == .notDetermined {
                        _ = try? await center.requestAuthorization(options: [.alert, .sound])
                    }
                }
        }.defaultSize(width: 1040, height: 680)
        .defaultLaunchBehavior(.presented)
        .windowToolbarStyle(.unifiedCompact(showsTitle: false))
        Window("Usage", id: "consumption") {
            ActivityPanel(project: delegate.inbox.project)
                .frame(minWidth: 570, minHeight: 470)
                .task { if delegate.inbox.project == nil { await delegate.inbox.refresh() } }
        }.defaultSize(width: 730, height: 630).defaultLaunchBehavior(.suppressed)
        Settings { SettingsView(caffeine: delegate.caffeine, inbox: delegate.inbox) }
            .windowStyle(.hiddenTitleBar)
            .defaultSize(width: 898, height: 503)
            .windowResizability(.contentMinSize)
            .commands {
                CommandGroup(after: .appSettings) {
                    @Bindable var caffeine = delegate.caffeine
                    Toggle("Caffeine Mode", isOn: $caffeine.isEnabled)
                }
            }
    }
}
