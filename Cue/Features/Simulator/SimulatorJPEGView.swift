import AppKit
import ImageIO
import QuartzCore

/// Video only. The WKWebView underneath owns focus, scrolling and all pointer events.
final class SimulatorJPEGView: NSView {
    private let surface = CALayer()
    private var frameIsLandscape: Bool?
    private var interfaceLandscape: Bool?
    private var process: Process?
    private var controlPipe: Pipe?
    private var displayTask: Task<Void, Never>?

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        surface.contentsGravity = .resize
        surface.frame = bounds
        surface.autoresizingMask = [.layerWidthSizable, .layerHeightSizable]
        layer?.zPosition = 1 // WebKit can add compositing views after navigation.
        layer?.addSublayer(surface)
        isHidden = true
        setAccessibilityElement(false)
    }

    required init?(coder: NSCoder) { nil }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    // FBSimulatorVideo delivers upright pixels, including after a quarter turn. Wait for
    // RocketSim's touch coordinate space to match before showing the new aspect ratio.
    func setInterfaceLandscape(_ landscape: Bool?) {
        interfaceLandscape = landscape
        updateVisibility()
    }

    private func updateVisibility() {
        isHidden = interfaceLandscape == nil || frameIsLandscape != interfaceLandscape
    }

    func start(deviceID: String) {
        let helper = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/sim-video")
        let process = Process(), output = Pipe(), control = Pipe()
        process.executableURL = helper
        let devices = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Developer/CoreSimulator/Devices")
        // Meta idb v1.7.8, minicap framing. Follow new framebuffer contents at their own cadence.
        process.arguments = ["stream", "--set", devices.path, "--udid", deviceID,
                             "--encoding", "minicap", "--scale", "0.75", "--compression-quality", "0.8"]
        process.standardInput = control
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch { return }
        self.process = process
        controlPipe = control
        let (frames, sink) = AsyncStream<CGImage>.makeStream(bufferingPolicy: .bufferingNewest(1))
        DispatchQueue(label: "Cue.SimulatorVideo.decode", qos: .userInitiated).async {
            Self.decode(output.fileHandleForReading, into: sink)
        }
        displayTask = Task { @MainActor [weak self] in
            for await frame in frames {
                guard let self, !Task.isCancelled else { return }
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                surface.contents = frame
                CATransaction.commit()
                let landscape = frame.width > frame.height
                if frameIsLandscape != landscape {
                    frameIsLandscape = landscape
                    updateVisibility()
                }
            }
            self?.stop()
        }
    }

    func stop() {
        displayTask?.cancel()
        displayTask = nil
        try? controlPipe?.fileHandleForWriting.close()
        controlPipe = nil
        if let process, process.isRunning { process.terminate() }
        process = nil
        frameIsLandscape = nil
        surface.contents = nil
        isHidden = true
    }

    nonisolated private static func decode(_ handle: FileHandle, into sink: AsyncStream<CGImage>.Continuation) {
        defer { try? handle.close(); sink.finish() }
        func read(_ count: Int) -> Data? {
            var bytes = Data()
            while bytes.count < count {
                guard let chunk = try? handle.read(upToCount: count - bytes.count), !chunk.isEmpty else { return nil }
                bytes.append(chunk)
            }
            return bytes
        }
        guard let header = read(24), header[0] == 1, header[1] == 24 else { return }
        while let length = read(4) {
            let size = length.withUnsafeBytes { Int(UInt32(littleEndian: $0.loadUnaligned(as: UInt32.self))) }
            guard (1...32_000_000).contains(size), let data = read(size) else { break }
            let keepReading = autoreleasepool {
                guard let source = CGImageSourceCreateWithData(data as CFData, nil),
                      let image = CGImageSourceCreateImageAtIndex(source, 0,
                          [kCGImageSourceShouldCacheImmediately: true] as CFDictionary) else { return false }
                if case .terminated = sink.yield(image) { return false }
                return true
            }
            if !keepReading { break }
        }
    }
}
