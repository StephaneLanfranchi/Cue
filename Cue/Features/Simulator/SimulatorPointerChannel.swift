import Foundation

/// The input queue owns the contact and its timer. Taps and releases always bypass the timer.
final class SimulatorPointerChannel: @unchecked Sendable {
    enum Action: String {
        case wheelDown, wheelMove, wheelUp, touchDown, touchMove, touchUp, tap
    }

    private let socket: URLSessionWebSocketTask
    private let queue = DispatchQueue(label: "Cue.simulator.pointer", qos: .userInteractive)
    private var timer: DispatchSourceTimer?
    private var lastContact: CGPoint?
    private var origin = CGPoint.zero
    private var destination = CGPoint.zero
    private var updatedAt: TimeInterval = 0
    private var interval: TimeInterval = 1 / 60
    private var closed = false
    private let availability: @Sendable (Bool) -> Void

    init(endpoint: URL, availability: @escaping @Sendable (Bool) -> Void) {
        socket = URLSession.shared.webSocketTask(with: endpoint)
        self.availability = availability
    }

    func start() {
        socket.resume()
        socket.sendPing { [weak self] error in
            guard let self else { return }
            queue.async { [self] in
                guard !self.closed else { return }
                guard error == nil else { self.disconnect(); return }
                self.availability(true)
                // RocketSim sends a message on this channel when an input fails.
                self.socket.receive { [weak self] _ in self?.stop() }
            }
        }
    }

    func stop() {
        queue.async { [self] in disconnect() }
    }

    func send(_ action: Action, at point: CGPoint) {
        queue.async { [self] in
            guard !closed else { return }
            let now = ProcessInfo.processInfo.systemUptime
            switch action {
            case .wheelDown:
                timer?.cancel()
                origin = point
                destination = point
                updatedAt = now
                interval = 1 / 60
                write(.touchDown, at: point)
                // Two input samples per 60 Hz display interval reduce missed iOS scroll updates.
                let source = DispatchSource.makeTimerSource(flags: .strict, queue: queue)
                source.schedule(deadline: .now(), repeating: .nanoseconds(1_000_000_000 / 120),
                                leeway: .microseconds(100))
                source.setEventHandler { [weak self] in self?.sample() }
                timer = source
                source.resume()
            case .wheelMove:
                guard timer != nil, let lastContact else { return }
                origin = lastContact
                destination = point
                interval = min(0.018, max(0.006, now - updatedAt))
                updatedAt = now
            case .wheelUp:
                guard timer != nil else { return }
                timer?.cancel()
                timer = nil
                if lastContact != point { write(.touchMove, at: point) }
                write(.touchUp, at: point)
            case .touchDown, .touchMove, .touchUp, .tap:
                write(action, at: point)
            }
        }
    }

    private func sample() {
        guard timer != nil, let lastContact, lastContact != destination else { return }
        let fraction = min(1, (ProcessInfo.processInfo.systemUptime - updatedAt) / interval)
        let point = CGPoint(x: origin.x + (destination.x - origin.x) * fraction,
                            y: origin.y + (destination.y - origin.y) * fraction)
        if point != lastContact { write(.touchMove, at: point) }
    }

    private func write(_ action: Action, at point: CGPoint) {
        let payload = #"{"action":"\#(action.rawValue)","x":\#(point.x),"y":\#(point.y)}"#
        lastContact = action == .touchUp || action == .tap ? nil : point
        socket.send(.string(payload)) { [weak self] error in
            if error != nil { self?.stop() }
        }
    }

    private func disconnect() {
        guard !closed else { return }
        closed = true
        timer?.cancel()
        timer = nil
        if let lastContact {
            let release = #"{"action":"touchUp","x":\#(lastContact.x),"y":\#(lastContact.y)}"#
            socket.send(.string(release)) { [socket] _ in socket.cancel(with: .goingAway, reason: nil) }
        } else {
            socket.cancel(with: .goingAway, reason: nil)
        }
        availability(false)
    }
}
