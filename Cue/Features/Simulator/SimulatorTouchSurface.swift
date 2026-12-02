import AppKit
import SwiftUI

/// Positions are fractions of the displayed image, with the origin at its top left.
enum SimulatorGesture {
    case tap(CGPoint)
    case swipe(from: CGPoint, to: CGPoint, duration: TimeInterval)

    func arguments(in canvas: CGSize) -> [String] {
        func coordinate(_ fraction: CGFloat, extent: CGFloat) -> Int {
            min(Int(extent) - 1, max(0, Int(fraction * extent)))
        }
        func point(_ value: CGPoint) -> [String] {
            [String(coordinate(value.x, extent: canvas.width)), String(coordinate(value.y, extent: canvas.height))]
        }
        switch self {
        case .tap(let location):
            return ["interact", "tap"] + point(location)
        case .swipe(let start, let end, let duration):
            return ["interact", "swipe", "--from", point(start).joined(separator: ","),
                    "--to", point(end).joined(separator: ","), "--duration", String(duration)]
        }
    }
}

struct SimulatorTouchSurface: NSViewRepresentable {
    let send: (SimulatorGesture) -> Void

    func makeNSView(context: Context) -> TouchView { TouchView() }
    func updateNSView(_ view: TouchView, context: Context) { view.send = send }

    final class TouchView: NSView {
        var send: ((SimulatorGesture) -> Void)?
        private var press: (position: CGPoint, time: TimeInterval)?
        private var wheelStart: CGPoint?
        private var wheelMovement = CGVector.zero
        private var wheelTimer: Timer?

        override var isFlipped: Bool { true }
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

        override func mouseDown(with event: NSEvent) {
            resetWheel()
            press = (convert(event.locationInWindow, from: nil), event.timestamp)
        }

        override func mouseUp(with event: NSEvent) {
            guard let press, bounds.width > 0, bounds.height > 0 else { return }
            self.press = nil
            let end = convert(event.locationInWindow, from: nil)
            if hypot(end.x - press.position.x, end.y - press.position.y) < 4 {
                if bounds.contains(end) { send?(.tap(normalized(end))) }
            } else {
                let swipeEnd = CGPoint(x: end.x, y: press.position.y - (end.y - press.position.y))
                send?(.swipe(from: normalized(press.position), to: normalized(swipeEnd),
                             duration: min(0.65, max(0.12, event.timestamp - press.time))))
            }
        }

        override func scrollWheel(with event: NSEvent) {
            if event.modifierFlags.contains(.option) {
                resetWheel()
                super.scrollWheel(with: event)
                return
            }
            guard event.momentumPhase.isEmpty, bounds.width > 0, bounds.height > 0 else { return }
            if event.phase.contains(.cancelled) { resetWheel(); return }
            let factor: CGFloat = event.hasPreciseScrollingDeltas ? 1 : 32
            if wheelStart == nil { wheelStart = convert(event.locationInWindow, from: nil) }
            wheelMovement.dx += event.scrollingDeltaX * factor
            let swipeDeltaY = event.isDirectionInvertedFromDevice ? -event.scrollingDeltaY : event.scrollingDeltaY
            wheelMovement.dy += swipeDeltaY * factor
            if event.phase.contains(.ended) { flushWheel(); return }
            guard wheelTimer == nil else { return }
            // Collect trackpad samples into one swipe. Never queue momentum from an earlier gesture.
            let timer = Timer(timeInterval: 0.12, repeats: false) { [weak self] _ in self?.flushWheel() }
            wheelTimer = timer
            RunLoop.main.add(timer, forMode: .common)
        }

        override func viewWillMove(toWindow newWindow: NSWindow?) {
            if newWindow == nil { resetWheel(); press = nil }
            super.viewWillMove(toWindow: newWindow)
        }

        private func normalized(_ point: CGPoint) -> CGPoint {
            CGPoint(x: min(1, max(0, point.x / bounds.width)), y: min(1, max(0, point.y / bounds.height)))
        }

        private func flushWheel() {
            defer { resetWheel() }
            guard window != nil, let start = wheelStart, bounds.width > 0, bounds.height > 0 else { return }
            let end = normalized(CGPoint(x: start.x + wheelMovement.dx, y: start.y + wheelMovement.dy))
            let origin = normalized(start)
            guard hypot((end.x - origin.x) * bounds.width, (end.y - origin.y) * bounds.height) >= 2 else { return }
            send?(.swipe(from: origin, to: end, duration: 0.18))
        }

        private func resetWheel() {
            wheelTimer?.invalidate()
            wheelTimer = nil
            wheelStart = nil
            wheelMovement = .zero
        }
    }
}
