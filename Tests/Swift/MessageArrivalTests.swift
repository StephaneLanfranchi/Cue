import SwiftUI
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
