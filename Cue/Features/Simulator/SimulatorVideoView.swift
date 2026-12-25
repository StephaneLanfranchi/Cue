import AppKit
import CoreImage
import IOSurface
import Metal
import QuartzCore

private struct SurfaceFrame {
    let surface: IOSurface
    let orientation: Int32

    var isLandscape: Bool {
        (surface.width > surface.height) != (orientation == 6 || orientation == 8)
    }
}

private final class SurfaceReceiver: NSObject, FrameClient {
    let (frames, sink) = AsyncStream<SurfaceFrame?>.makeStream(bufferingPolicy: .bufferingNewest(1))
    // NSXPCConnection invokes exported methods on its serial message queue.
    private var current: SurfaceFrame?

    func mount(_ surface: IOSurface?, orientation: Int32) {
        current = surface.map { SurfaceFrame(surface: $0, orientation: orientation) }
        sink.yield(current)
    }

    func rendered() { if let current { sink.yield(current) } }
    func ended() { sink.finish() }
}

private final class SurfaceRenderer {
    let layer = CAMetalLayer()
    private let commands: MTLCommandQueue
    private let context: CIContext
    // swift-format-ignore: NeverForceUnwrap
    private let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!

    init?() {
        guard let device = MTLCreateSystemDefaultDevice(), let commands = device.makeCommandQueue() else { return nil }
        self.commands = commands
        context = CIContext(mtlDevice: device, options: [.cacheIntermediates: false])
        layer.device = device
        layer.framebufferOnly = false
        // WindowServer composites the finished drawable at its next display opportunity.
        layer.displaySyncEnabled = false
        layer.presentsWithTransaction = false
        layer.autoresizingMask = [.layerWidthSizable, .layerHeightSizable]
    }

    /// Called serially off the event thread. Waiting for a drawable must never hold up RocketSim input.
    func draw(_ frame: SurfaceFrame, onFailure: @escaping () -> Void) -> Bool {
        // A minimized window can temporarily exhaust its drawables.
        guard let drawable = layer.nextDrawable() else { return false }
        guard let command = commands.makeCommandBuffer() else { onFailure(); return false }
        let image = CIImage(ioSurface: frame.surface).oriented(forExifOrientation: frame.orientation)
        let extent = image.extent
        let size = CGSize(width: drawable.texture.width, height: drawable.texture.height)
        let scaled = image.transformed(by: CGAffineTransform(translationX: -extent.minX, y: -extent.minY))
            .transformed(by: CGAffineTransform(scaleX: size.width / extent.width, y: size.height / extent.height))
        context.render(scaled, to: drawable.texture, commandBuffer: command,
                       bounds: CGRect(origin: .zero, size: size), colorSpace: colorSpace)
        command.addCompletedHandler { buffer in
            if buffer.status == .error { onFailure() }
        }
        command.present(drawable)
        command.commit()
        return true
    }
}

/// The local preview underneath continues to own focus, scrolling and pointer events.
final class SimulatorVideoView: NSView {
    private let renderer = SurfaceRenderer()
    private var connection: NSXPCConnection?
    private var receiverTask: Task<Void, Never>?
    private var renderTask: Task<Void, Never>?
    private var startupTimeout: Task<Void, Never>?
    private var draw: AsyncStream<SurfaceFrame>.Continuation?
    private var lastFrame: SurfaceFrame?
    private var interfaceLandscape: Bool?
    private var deviceID: String?
    private var fallback: SimulatorJPEGView?

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.zPosition = 1
        if let renderer {
            renderer.layer.frame = bounds
            layer?.addSublayer(renderer.layer)
        }
        isHidden = true
        setAccessibilityElement(false)
    }

    required init?(coder: NSCoder) { nil }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func layout() {
        super.layout()
        updateDrawableSize()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        updateDrawableSize()
    }

    private func updateDrawableSize() {
        guard let renderer else { return }
        let pixels = convertToBacking(bounds).size
        let size = CGSize(width: max(1, pixels.width.rounded()), height: max(1, pixels.height.rounded()))
        guard renderer.layer.drawableSize != size else { return }
        renderer.layer.drawableSize = size
        displayLatest()
    }

    func setInterfaceLandscape(_ landscape: Bool?) {
        interfaceLandscape = landscape
        if let fallback { fallback.setInterfaceLandscape(landscape) }
        else { displayLatest() }
    }

    func start(deviceID: String) {
        stop()
        self.deviceID = deviceID
        let service = Bundle.main.bundleURL.appendingPathComponent("Contents/XPCServices/CueSurface.xpc")
        guard let renderer, FileManager.default.fileExists(atPath: service.path) else { useJPEG(); return }
        renderer.layer.isHidden = false
        let client = SurfaceReceiver()
        let connection = NSXPCConnection(serviceName: "org.cueapp.Cue.Surface")
        connection.exportedInterface = NSXPCInterface(with: FrameClient.self)
        connection.exportedObject = client
        connection.remoteObjectInterface = NSXPCInterface(with: FrameSource.self)
        connection.invalidationHandler = { client.ended() }
        connection.interruptionHandler = { client.ended() }
        connection.resume()
        self.connection = connection
        let (frames, sink) = AsyncStream<SurfaceFrame>.makeStream(bufferingPolicy: .bufferingNewest(1))
        draw = sink
        renderTask = Task.detached(priority: .userInitiated) { [weak self] in
            var displayed = false
            for await frame in frames {
                guard !Task.isCancelled else { return }
                let submitted = autoreleasepool { renderer.draw(frame, onFailure: client.ended) }
                if submitted && !displayed {
                    displayed = true
                    await self?.didSubmitFirstFrame(to: connection)
                }
            }
        }
        receiverTask = Task { @MainActor [weak self] in
            for await frame in client.frames {
                guard let self, !Task.isCancelled else { return }
                lastFrame = frame
                displayLatest()
            }
            if !Task.isCancelled { self?.useJPEG() }
        }
        startupTimeout = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(4))
            if !Task.isCancelled { self?.useJPEG() }
        }
        (connection.remoteObjectProxyWithErrorHandler { _ in client.ended() } as? FrameSource)?.start(deviceID)
    }

    private func didSubmitFirstFrame(to connection: NSXPCConnection) {
        if self.connection === connection { startupTimeout?.cancel() }
    }

    private func displayLatest() {
        guard fallback == nil else { return }
        guard let frame = lastFrame, interfaceLandscape == frame.isLandscape else { isHidden = true; return }
        isHidden = false
        draw?.yield(frame)
    }

    private func useJPEG() {
        guard let deviceID, fallback == nil else { return }
        stopSurface()
        let helper = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/sim-video")
        guard FileManager.default.isExecutableFile(atPath: helper.path) else { isHidden = true; return }
        let view = SimulatorJPEGView(frame: bounds)
        view.autoresizingMask = [.width, .height]
        addSubview(view)
        fallback = view
        view.setInterfaceLandscape(interfaceLandscape)
        view.start(deviceID: deviceID)
        isHidden = false
    }

    private func stopSurface() {
        startupTimeout?.cancel()
        startupTimeout = nil
        receiverTask?.cancel()
        receiverTask = nil
        draw?.finish()
        draw = nil
        renderTask?.cancel()
        renderTask = nil
        connection?.invalidate()
        connection = nil
        lastFrame = nil
        renderer?.layer.isHidden = true
    }

    func stop() {
        stopSurface()
        fallback?.stop()
        fallback?.removeFromSuperview()
        fallback = nil
        deviceID = nil
        isHidden = true
    }
}
