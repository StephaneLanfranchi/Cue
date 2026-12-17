import SwiftUI
import SQLite3
@testable import Cue

@main
struct MessageArrivalTests {
    @MainActor static func main() async throws {
        _ = NSApplication.shared
        let reader = Reader()
        let host = NSHostingView(rootView: LastReply(reader: reader))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 40, height: 40),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.contentView = host
        window.display()

        // A reply received while scrolled up must stay visible when the reader returns.
        for atEnd in [false, true, false, true] {
            reader.atEnd = atEnd
            try await Task.sleep(for: .milliseconds(50))
            host.layoutSubtreeIfNeeded()
            let image = host.bitmapImageRepForCachingDisplay(in: host.bounds)!
            host.cacheDisplay(in: host.bounds, to: image)
            let pixel = image.colorAt(x: image.pixelsWide / 2, y: image.pixelsHigh / 2)
            precondition((pixel?.usingColorSpace(.deviceRGB)?.redComponent ?? 0) > 0.9,
                         "Returning to the latest reply hid it or replayed its entrance.")
        }
        print("Verified message visibility after returning to the end of a conversation.")
        try await verifyQuestionNavigation(in: window)
    }

    @MainActor private static func verifyQuestionNavigation(in window: NSWindow) async throws {
        // Never seed the user's relay. Tests/run.sh launches us with a disposable home.
        let home = URL(fileURLWithPath: CommandLine.arguments[1]).resolvingSymlinksInPath()
        precondition(LocalMail.relay.resolvingSymlinksInPath().path.hasPrefix(home.path + "/"))
        try FileManager.default.createDirectory(at: LocalMail.relay, withIntermediateDirectories: true)
        let file = LocalMail.relay.appending(path: "runtime.sqlite3")
        var db: OpaquePointer?
        precondition(sqlite3_open(file.path, &db) == SQLITE_OK)
        defer { sqlite3_close(db) }
        let sql = """
            CREATE TABLE turns(id,project,request_id,agent,started,status,tasks,owner_pid,updated,detail,receipt);
            CREATE TABLE chat_turns(turn_id,parent);
            CREATE TABLE chat_questions(turn_id,payload,response,created,answered);
            INSERT INTO turns VALUES('q','/demo',3,'Codex',1,'completed','[]',NULL,2,NULL,0);
            INSERT INTO chat_turns VALUES('q',3);
            INSERT INTO chat_questions VALUES('q','{"title":"Which route?","context":"Map","choices":[]}', 'North',1,2);
            """
        precondition(sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK)

        let inbox = Inbox()
        let messages = (1...100).map { id in
            let request = !id.isMultiple(of: 2)
            return Message(id: id, projectID: 1, thread: "A", subject: "Map",
                           body: id == 3 ? String(repeating: "Which route?\n", count: 32) : "Map \(id)",
                           author: request ? "You" : "Codex", date: .now, parent: request ? nil : id - 1,
                           readerConfirmed: false, mode: ChatMode(addressing: .codex))
        }
        let location = Location.thread(1, "A")
        func transcript(_ messages: [Message]) -> some View {
            let chat = Conversation(id: location, messages: messages, lastActivity: .now)
            return Transcript(conversation: chat, project: Project(id: 1, directory: "/demo"),
                              mailbox: inbox.mailbox, inbox: inbox, openReference: { _ in })
                .frame(width: 520, height: 360)
        }
        let host = NSHostingView(rootView: transcript(messages))
        window.contentView = host
        window.setContentSize(NSSize(width: 520, height: 360))
        window.setFrameOrigin(NSPoint(x: -30000, y: -30000))
        window.orderBack(nil)
        window.display()

        func waitFor(_ passage: NotificationPassage) async throws {
            for _ in 0..<100 {
                if inbox.visiblePassages.contains(passage) { return }
                try await Task.sleep(for: .milliseconds(30))
            }
            preconditionFailure("Passage did not become visible: \(passage)")
        }
        try await waitFor(.init(message: 100))

        func lastReply(in view: NSView) -> NSTextView? {
            if let text = view as? NSTextView, text.string == "Map 100" { return text }
            for child in view.subviews {
                if let text = lastReply(in: child) { return text }
            }
            return nil
        }
        guard let scroll = lastReply(in: host)?.enclosingScrollView else { preconditionFailure("Missing transcript scroll view") }
        func replyPosition() -> CGFloat {
            guard let text = lastReply(in: host) else { preconditionFailure("Lost the last reply") }
            return text.convert(text.bounds, to: scroll).minY
        }
        func scrollTo(_ y: CGFloat) async throws {
            scroll.contentView.scroll(to: NSPoint(x: 0, y: y))
            scroll.reflectScrolledClipView(scroll.contentView)
            try await Task.sleep(for: .milliseconds(100))
        }
        func reply(_ id: Int) -> Message {
            Message(id: id, projectID: 1, thread: "A", subject: "Map", body: "Updated route \(id)",
                    author: "Codex", date: .now, parent: 99, readerConfirmed: false, mode: ChatMode(addressing: .codex))
        }
        // A short upward gesture must release automatic following before the next reply.
        try await Task.sleep(for: .milliseconds(350))
        let bottom = replyPosition()
        try await scrollTo(scroll.documentVisibleRect.minY - 20)
        let reading = replyPosition()
        precondition(reading > bottom + 10)
        host.rootView = transcript(messages + [reply(101)])
        try await Task.sleep(for: .milliseconds(350))
        precondition(abs(replyPosition() - reading) < 2, "A reply interrupted reading near the end")
        try await scrollTo(scroll.documentView!.bounds.maxY - scroll.documentVisibleRect.height)
        host.rootView = transcript(messages + [reply(101), reply(102)])
        try await waitFor(.init(message: 102))
        print("Verified reading near the end and resuming automatic following.")

        let question = NotificationPassage(message: 3, turn: "q")
        precondition(!inbox.visiblePassages.contains(question))
        inbox.notificationDestination = NotificationDestination(location: location, passage: question)
        try await waitFor(question)
        print("Verified navigation to an offscreen question below a long message.")
    }

    @MainActor @Observable fileprivate final class Reader {
        var atEnd = false
    }

    private struct LastReply: View {
        let reader: Reader

        var body: some View {
            Color.white.modifier(CueEntrance(enabled: reader.atEnd, rise: 2))
                .frame(width: 40, height: 40)
                .background(Color.black)
        }
    }
}
