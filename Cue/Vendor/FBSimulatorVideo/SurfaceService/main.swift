import FBControlCore
import FBSimulatorControl
import Foundation
import IOSurface

/// Each client follows one booted simulator. Its surface travels over XPC only
/// when remounted. A rendered frame only needs a notification.
private final class Session: NSObject, FrameSource {
    private let client: FrameClient
    private let lock = NSLock()
    private var task: Task<Void, Never>?
    private var closed = false

    init(client: FrameClient) { self.client = client }

    func start(_ device: String) {
        guard UUID(uuidString: device) != nil else { client.ended(); return }
        lock.withLock {
            guard !closed, task == nil else { return }
            task = Task { [client] in
                do { try await Self.follow(device: device, client: client) }
                catch { /* The client falls back when the stream ends. */ }
                if !Task.isCancelled { client.ended() }
            }
        }
    }

    func stop() {
        lock.withLock {
            closed = true
            task?.cancel()
            task = nil
        }
    }

    private static func follow(device: String, client: FrameClient) async throws {
        let logger = ControlCoreGlobalConfiguration.systemLogger(writingToStderr: true, debugLogging: false)
        let devices = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Developer/CoreSimulator/Devices")
        let control = try SimulatorControlBootstrap(configuration: .init(deviceSetPath: devices.path, logger: logger))
        guard let simulator = control.set.simulator(withUDID: device), simulator.state == .booted else { return }
        let framebuffer = try await simulator.framebuffer.connect(display: .active)
        let attachment = try framebuffer.attach()
        defer { attachment.cancel() }

        var surface = attachment.initialSurface
        var configuration = attachment.initialConfiguration
        func mount() {
            // Match the incoming display before the current one during a display transition,
            // in the same order as FBSimulatorVideo's interfaceRotation(of:).
            var candidates = [SimulatorDisplayGeometry]()
            if let configuration {
                if case let .transitioning(incoming?) = configuration.phase { candidates.append(incoming.geometry) }
                switch configuration.active {
                case .identified(let display): candidates.append(display.geometry)
                case .unidentified(let geometry): candidates.append(geometry)
                default: break
                }
                candidates += configuration.displays.map(\.geometry)
            }
            let geometry = surface.flatMap { surface in
                candidates.first { $0.surfacePixelSize == CGSize(width: surface.width, height: surface.height) }
            }
            client.mount(surface, orientation: geometry?.rotation.exifOrientation ?? 1)
        }
        mount()
        for await event in attachment.events {
            try Task.checkCancellation()
            switch event {
            case .frameRendered: client.rendered()
            case .surfaceChanged(let next): surface = next; mount()
            case .configurationChanged(let next): configuration = next; mount()
            case .ended: return
            @unknown default: return
            }
        }
    }
}

private final class Delegate: NSObject, NSXPCListenerDelegate {
    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        connection.exportedInterface = NSXPCInterface(with: FrameSource.self)
        connection.remoteObjectInterface = NSXPCInterface(with: FrameClient.self)
        guard let client = connection.remoteObjectProxy as? FrameClient else { return false }
        let session = Session(client: client)
        connection.exportedObject = session
        connection.invalidationHandler = { session.stop() }
        connection.resume()
        return true
    }
}

private let delegate = Delegate()
let listener = NSXPCListener.service()
listener.delegate = delegate
listener.resume()
