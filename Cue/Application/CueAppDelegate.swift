import AppKit
import UserNotifications

@MainActor final class CueAppDelegate: NSObject, NSApplicationDelegate, UNUserNotificationCenterDelegate {
    let caffeine = CaffeineMode()
    let inbox = Inbox()
    let composition = ChatComposition()
    private var detectionTask: Task<Void, Never>?
    private var refreshTask: Task<Void, Never>?
    var showInbox: (() -> Void)?

    func applicationWillFinishLaunching(_ notification: Notification) {
        (AppTheme(rawValue: UserDefaults.standard.string(forKey: AppTheme.key) ?? "") ?? .automatic).apply()
        UNUserNotificationCenter.current().delegate = self
    }

    private var sessionInput: Pipe?
    private var sessionProcess: Process?

    func applicationDidFinishLaunching(_ notification: Notification) {
        do {
            try FileManager.default.createDirectory(at: LocalMail.relay, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
        } catch {
            NSAlert(error: error).runModal()
            return
        }
        caffeine.restore()
        detectionTask = Task(priority: .utility) {
            while !Task.isCancelled {
                await ModelChoices.shared.refreshIfNeeded()
                do { try await Task.sleep(for: .seconds(30)) } catch { break }
            }
        }
        refreshTask = Task {
            while !Task.isCancelled {
                await inbox.refresh()
                await refreshCaffeine()
                do { try await Task.sleep(for: .seconds(3)) } catch { break }
            }
        }
        let process = Process()
        let input = Pipe()
        process.arguments = ["-IB", LocalMail.scripts.appending(path: "app_session.py").path]
        var env = LocalMail.processEnvironment
        env["PATH"] = LocalMail.executablePath
        process.environment = env
        process.standardInput = input
        process.standardOutput = FileHandle.nullDevice
        do {
            process.executableURL = try LocalMail.python.get()
            try process.run()
            sessionInput = input
            sessionProcess = process
        } catch {
            NSAlert(error: error).runModal()
        }
    }

    private func refreshCaffeine() async {
        let discussions = inbox.caffeineDiscussions
        let enabled = Set(discussions.map(\.location))
        let running = sessionProcess?.isRunning == true
        let active = await Task.detached(priority: .utility) {
            (try? CaffeineDiscussion.working(in: discussions, relay: LocalMail.relay, relayRunning: running)) ?? []
        }.value
        guard !Task.isCancelled else { return }
        caffeine.update(working: active.union(composition.sending), enabled: enabled.filter { inbox.usesCaffeine($0) })
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        !caffeine.isEnabled && inbox.caffeineDiscussions.isEmpty
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag, let showInbox {
            showInbox()
            return false
        }
        return true
    }

    func applicationWillTerminate(_ notification: Notification) {
        composition.saveRecentDrafts(in: inbox)
        caffeine.stop()
        refreshTask?.cancel()
        detectionTask?.cancel()
        try? sessionInput?.fileHandleForWriting.close()
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter,
                                willPresent notification: UNNotification) async -> UNNotificationPresentationOptions {
        let content = notification.request.content
        if let message = content.userInfo["message"] as? Int,
           let location = inbox.visibleConversation, location.pinKey == content.threadIdentifier {
            let passage = NotificationPassage(message: message, turn: content.userInfo["turn"] as? String)
            // Mail and inline questions are refreshed independently of delivery.
            await inbox.refresh()
            for _ in 0..<12 {
                guard NSApp.isActive, inbox.visibleConversation == location else { break }
                if inbox.visiblePassages.contains(passage) { return [] }
                try? await Task.sleep(for: .milliseconds(200))
            }
        }
        return [.banner, .list, .sound]
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter,
                                didReceive response: UNNotificationResponse) async {
        let content = response.notification.request.content
        if let number = content.userInfo["message"] as? Int {
            inbox.pendingNotification = (.init(message: number, turn: content.userInfo["turn"] as? String), content.threadIdentifier)
            showInbox?()
            NSApp.activate()
            await inbox.refresh()
        }
    }
}
