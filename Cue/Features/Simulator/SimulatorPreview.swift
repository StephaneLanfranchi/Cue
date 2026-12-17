import ImageIO
import SwiftUI
import UniformTypeIdentifiers

private struct LocalSimulator: Decodable, Identifiable {
    let udid, name, state: String
    let deviceTypeIdentifier: String?
    var isTablet: Bool { (deviceTypeIdentifier ?? name).localizedCaseInsensitiveContains("iPad") }
    var isBooted: Bool { state == "Booted" }
    var runtime = ""
    var id: String { udid }
    var label: String { "\(name) · \(runtime)" }
    private enum CodingKeys: String, CodingKey { case udid, name, state, deviceTypeIdentifier }
}

// Read on one queue and inspected only after its DispatchWorkItem completes.
private final class SimulatorCommandDiagnostic: @unchecked Sendable {
    let handle: FileHandle
    private(set) var data = Data()
    init(handle: FileHandle) { self.handle = handle }
    func read() { data = handle.readDataToEndOfFile() }
}

private enum SimulatorInputError: LocalizedError {
    case screenChanged
    case inputUnavailable

    var errorDescription: String? {
        switch self {
        case .screenChanged: String(localized: "The screen has changed. Click the intended area again.")
        case .inputUnavailable: String(localized: "The device is finishing a transition. Check its screen before repeating the gesture.")
        }
    }
}

private actor SimulatorReader {
    func devices() throws -> [LocalSimulator] {
        struct Inventory: Decodable { let devices: [String: [LocalSimulator]] }
        let bytes = try run(["list", "devices", "available", "-j"])
        let inventory = try JSONDecoder().decode(Inventory.self, from: bytes)
        let prefix = "com.apple.CoreSimulator.SimRuntime.iOS-"
        return inventory.devices.filter { $0.key.hasPrefix(prefix) }.flatMap { key, devices in
            devices.map { device in
                var labelled = device
                labelled.runtime = "iOS " + key.dropFirst(prefix.count).split(separator: "-")
                    .prefix(while: { $0.allSatisfy(\.isNumber) }).joined(separator: ".")
                return labelled
            }
        }.sorted { $0.label.localizedStandardCompare($1.label) == .orderedAscending }
    }

    nonisolated func boot(_ device: LocalSimulator) async throws {
        _ = try run(["bootstatus", device.udid, "-b"], timeout: 240)
    }

    func screenshot(_ device: String, type: String) throws -> Data {
        let files = FileManager.default
        let directory = files.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try files.createDirectory(at: directory, withIntermediateDirectories: false,
                                  attributes: [.posixPermissions: 0o700])
        defer { try? files.removeItem(at: directory) }
        // Some simctl versions treat "-" as a filename even when their help advertises stdout.
        let file = directory.appending(path: "screen." + type)
        _ = try run(["io", device, "screenshot", "--display=internal", "--type=" + type, file.path])
        return try Data(contentsOf: file, options: .mappedIfSafe)
    }

    func frame(for device: String) throws -> CGImage {
        let data = try screenshot(device, type: "jpeg")
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int else {
            throw MailError(String(localized: "Simulator image unavailable."))
        }
        let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                        kCGImageSourceCreateThumbnailWithTransform: true,
                                        kCGImageSourceShouldCacheImmediately: true,
                                        kCGImageSourceThumbnailMaxPixelSize: max(width, height)]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            throw MailError(String(localized: "Simulator image unavailable."))
        }
        return image
    }

    nonisolated static let homeTool = [
        "/Applications/RocketSim.app/Contents/Resources/CLI/rocketsim",
        "/opt/homebrew/bin/rocketsim", "/usr/local/bin/rocketsim"
    ].first { FileManager.default.isExecutableFile(atPath: $0) }

    nonisolated func liveURL(for device: String) async throws -> URL {
        struct Preview: Decodable { let udid: String; let url: URL }
        struct Reply: Decodable { let data: Preview }
        // RocketSim reuses the selected device's preview if it already has one.
        let data = try await rocket(["preview", "--udid", device, "--port", String(Int.random(in: 49152...65535))])
        let preview = try JSONDecoder().decode(Reply.self, from: data).data
        let url = preview.url
        guard preview.udid.caseInsensitiveCompare(device) == .orderedSame, url.scheme == "http",
              ["localhost", "127.0.0.1", "::1", "[::1]"].contains(url.host ?? ""),
              let port = url.port, (1...65535).contains(port), url.user == nil, url.password == nil else {
            throw MailError(String(localized: "Local preview unavailable."))
        }
        return url
    }

    nonisolated func rotate(_ device: String) async throws {
        _ = try await command(["device", "orientation", "rotate", "--device", device, "right",
                               "--timeout", "18"], xcrunTool: "devicectl")
    }

    nonisolated func home(_ device: String) async throws {
        _ = try await rocket(["interact", "button", "home", "--udid", device])
    }

    nonisolated func send(_ gesture: SimulatorGesture, to device: String, image: CGSize) async throws {
        struct Snapshot: Decodable {
            struct Screen: Decodable { let canvasSize: [CGFloat]; let screenHash, udid: String }
            let data: Screen
        }
        func currentScreen() async throws -> Snapshot.Screen {
            let bytes = try await rocket(["elements", "--agent", "--agent-mode", "debug", "--udid", device])
            return try JSONDecoder().decode(Snapshot.self, from: bytes).data
        }
        let screen: Snapshot.Screen
        do { screen = try await currentScreen() }
        catch SimulatorInputError.inputUnavailable {
            // Only a read failed. No touch has been sent.
            try await Task.sleep(for: .milliseconds(350))
            screen = try await currentScreen()
        }
        guard screen.udid == device, screen.canvasSize.count == 2 else { throw SimulatorInputError.screenChanged }
        let size = CGSize(width: screen.canvasSize[0], height: screen.canvasSize[1])
        guard size.width >= 1, size.height >= 1,
              abs(image.width * size.height / size.width - image.height) < 2 else {
            throw SimulatorInputError.screenChanged
        }
        try Task.checkCancellation()
        // RocketSim validates the snapshot before dispatch. Never replay a touch at stale coordinates.
        _ = try await rocket(gesture.arguments(in: size) + ["--udid", device, "--screen", screen.screenHash])
    }

    nonisolated private func rocket(_ arguments: [String]) async throws -> Data {
        guard let tool = Self.homeTool else { throw MailError(String(localized: "RocketSim is required to control this screen.")) }
        return try await command(arguments, executable: tool)
    }

    nonisolated func command(_ arguments: [String], executable: String = "/usr/bin/xcrun",
                             xcrunTool: String = "simctl", timeout: Double = 25) async throws -> Data {
        let process = Process()
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try run(arguments, timeout: timeout, executable: executable, xcrunTool: xcrunTool, process: process)
        } onCancel: {
            if process.isRunning { process.terminate() }
        }
    }

    nonisolated private func run(_ arguments: [String], timeout seconds: Double = 25,
                                 executable: String = "/usr/bin/xcrun", xcrunTool: String = "simctl",
                                 process: Process = Process()) throws -> Data {
        let pipe = Pipe()
        process.executableURL = URL(filePath: executable)
        process.arguments = executable == "/usr/bin/xcrun" ? [xcrunTool] + arguments : arguments
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = pipe
        let errors = Pipe()
        process.standardError = errors
        try process.run()
        // Drain both channels concurrently. A full stderr pipe can otherwise stall the child.
        let diagnostic = SimulatorCommandDiagnostic(handle: errors.fileHandleForReading)
        let readErrors = DispatchWorkItem { diagnostic.read() }
        DispatchQueue.global(qos: .utility).async(execute: readErrors)
        if Task.isCancelled, process.isRunning { process.terminate() }
        let timeout = DispatchWorkItem { if process.isRunning { process.terminate() } }
        DispatchQueue.global().asyncAfter(deadline: .now() + seconds, execute: timeout)
        defer { timeout.cancel() }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        readErrors.wait()
        try Task.checkCancellation()
        guard process.terminationStatus == 0 else {
            struct Failure: Decodable {
                struct Detail: Decodable { let code, message: String }
                let error: Detail
            }
            if let detail = (try? JSONDecoder().decode(Failure.self, from: data).error)
                ?? (try? JSONDecoder().decode(Failure.self, from: diagnostic.data).error) {
                if detail.code == "snapshot_changed" { throw SimulatorInputError.screenChanged }
                if detail.message.localizedCaseInsensitiveContains("no translation object returned") {
                    throw SimulatorInputError.inputUnavailable
                }
                throw MailError(detail.message)
            }
            let name = executable == "/usr/bin/xcrun" ? xcrunTool : URL(filePath: executable).lastPathComponent
            if process.terminationReason == .uncaughtSignal && process.terminationStatus == SIGTERM {
                throw MailError(String(localized: "\(name) didn’t respond within \(Int(seconds)) seconds."))
            }
            let reason = String(decoding: diagnostic.data.suffix(2048), as: UTF8.self)
                .split(whereSeparator: \.isNewline).last.map { String($0.prefix(280)) }
            throw MailError(reason.map { String(localized: "\(name): \($0)") } ?? String(localized: "\(name) exited with code \(process.terminationStatus)."))
        }
        return data
    }
}

@MainActor
private final class SimulatorRecording: ObservableObject {
    @Published private(set) var process: Process?
    @Published private(set) var isStopping = false
    @Published var error: String?

    func start(device: String, destination: URL) {
        guard process == nil else { return }
        let temporary = destination.deletingLastPathComponent().appending(path: ".\(UUID().uuidString).mov")
        let task = Process()
        task.executableURL = URL(filePath: "/usr/bin/xcrun")
        task.arguments = ["simctl", "io", device, "recordVideo", "--display=internal", temporary.path]
        task.standardInput = FileHandle.nullDevice
        task.standardError = FileHandle.nullDevice
        task.standardOutput = FileHandle.nullDevice
        task.terminationHandler = { [self] completed in
            Task { @MainActor in
                defer { process = nil; isStopping = false }
                let files = FileManager.default
                defer { try? files.removeItem(at: temporary) }
                do {
                    guard completed.terminationStatus == 0,
                          (try temporary.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0) > 0 else {
                        throw MailError(String(localized: "Video recording failed."))
                    }
                    if files.fileExists(atPath: destination.path) {
                        _ = try files.replaceItemAt(destination, withItemAt: temporary)
                    } else {
                        try files.moveItem(at: temporary, to: destination)
                    }
                } catch { self.error = error.localizedDescription }
            }
        }
        do {
            try task.run()
            process = task
        } catch { self.error = error.localizedDescription }
    }

    func stop() {
        guard let process, process.isRunning, !isStopping else { return }
        isStopping = true
        process.interrupt()
    }
}

struct SimulatorPreview: View {
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.displayScale) private var displayScale
    let compact: Bool

    @State private var reader = SimulatorReader()
    @State private var devices: [LocalSimulator]?
    @SceneStorage("mail.simulator.selected") private var selected = ""
    @State private var starting: String?
    @State private var inventoryFailure: String?
    @State private var commandFailure: String?
    @State private var inputNotice: String?
    @State private var frame: CGImage?
    @State private var frameDevice = ""
    @State private var frameFailed = false
    @State private var inputTask: Task<Void, Never>?
    @State private var inputID: UUID?
    @State private var isRotating = false
    @State private var liveControls = SimulatorLiveScreen.Controls()
    @State private var liveURL: URL?
    @State private var liveDevice = ""
    @State private var liveAttempt = 0
    @State private var usingFallback = false
    @State private var liveLandscape: Bool?
    private var liveTarget: String? {
        scenePhase == .background || SimulatorReader.homeTool == nil ? nil : device?.id
    }
    private var liveReady: Bool { liveDevice == liveTarget && liveTarget != nil && liveLandscape != nil }

    @State private var frameRevision = 0
    @State private var zoom: CGFloat?
    @State private var viewport = CGSize.zero
    @StateObject private var recording = SimulatorRecording()

    private var device: LocalSimulator? { devices?.first { $0.id == selected && $0.isBooted } }
    private var image: CGImage? { frameDevice == device?.id ? frame : nil }
    private var stageColor: Color { Color("DiscussionSurface") }
    private var canCapture: Bool { device != nil && image != nil }

    var body: some View {
        VStack(spacing: 0) {
            if !compact {
                menuBar
                deviceBar
                Divider()
            }
            stage
            if usingFallback && !liveReady && !compact {
                Text("Snapshot preview · Reconnecting to live video…")
                    .font(.caption).foregroundStyle(ReviewColor.muted)
            }
            if let inputNotice {
                Label(inputNotice, tabler: "info-circle", size: 14).font(.callout).foregroundStyle(ReviewColor.muted)
                    .fixedSize(horizontal: false, vertical: true).padding(.horizontal, 10)
            }
            if !compact { actionBar.disabled(device == nil) }
        }
        .background(stageColor)
        .task(id: scenePhase != .background) {
            guard scenePhase != .background else { return }
            while !Task.isCancelled {
                await refresh()
                try? await Task.sleep(for: .seconds(5))
            }
        }
        .task(id: liveTarget) {
            liveURL = nil
            liveLandscape = nil
            usingFallback = false
            guard let id = liveTarget else { return }
            liveDevice = id
            while !Task.isCancelled {
                if !liveReady {
                    let url = try? await reader.liveURL(for: id)
                    guard !Task.isCancelled else { return }
                    liveAttempt += 1
                    liveURL = url
                }
                try? await Task.sleep(for: .seconds(12))
                guard !Task.isCancelled else { return }
                usingFallback = !liveReady
            }
        }
        .task(id: scenePhase == .background || liveReady ? nil : device.map { "\($0.id)/\(frameRevision)" }) {
            guard scenePhase != .background, !liveReady, let id = device?.id else { return }
            frameFailed = false
            while !Task.isCancelled {
                let next = try? await reader.frame(for: id)
                guard !Task.isCancelled else { return }
                if let next {
                    frame = next
                    frameDevice = id
                }
                frameFailed = next == nil
                try? await Task.sleep(for: .seconds(compact ? 2 : 0.6))
            }
        }
        .onChange(of: selected) {
            zoom = nil
            cancelInput()
        }
        .onChange(of: scenePhase) { if scenePhase == .background { cancelInput() } }
        .onDisappear { cancelInput(); recording.stop() }
        .alert("iOS Simulator", isPresented: Binding(
            get: { commandFailure != nil || recording.error != nil },
            set: { if !$0 { commandFailure = nil; recording.error = nil } }
        )) {
            Button("OK") { commandFailure = nil; recording.error = nil }
        } message: { Text(commandFailure ?? recording.error ?? "") }
    }

    private var menuBar: some View {
        HStack(spacing: 15) {
            Menu("Edit") {
                Button("Copy screenshot") { capture(.copy) }.disabled(!canCapture)
                Button("Annotate a screenshot in Preview…") { capture(.annotate) }.disabled(!canCapture)
            }.fixedSize()
            SimulatorDeviceMenu(deviceID: device?.id, run: { arguments, executable, timeout in
                try await reader.command(arguments, executable: executable, timeout: timeout)
            }, reportFailure: { commandFailure = $0 })
            .id(device?.id)
            Menu("View") {
                Button("Zoom out") { stepZoom(1 / 1.25) }
                Button("Fit to window") { zoom = nil }
                Button("One screen pixel per captured pixel") { zoom = 1 }
                Button("Zoom in") { stepZoom(1.25) }
                Divider()
                Button("Rotate device right") { rotate() }
            }.fixedSize().disabled(!canCapture)
            Spacer(minLength: 0)
        }
        .menuStyle(.borderlessButton)
        .padding(.horizontal, 12).frame(height: 34)
    }

    private var deviceBar: some View {
        HStack(spacing: 2) {
            Menu {
                deviceChoices
            } label: {
                HStack(spacing: 5) {
                    Text(startingDeviceName ?? device?.name ?? String(localized: "Choose a device")).lineLimit(1)
                    if let device, starting == nil { Text(device.runtime).font(.caption).foregroundStyle(ReviewColor.muted).lineLimit(1) }
                    TablerIcon("chevron-down", size: 11).foregroundStyle(ReviewColor.muted)
                }
            }
            .menuStyle(.borderlessButton).menuIndicator(.hidden)
            .accessibilityLabel("Choose a device").accessibilityValue(device?.label ?? String(localized: "No devices"))
            Spacer(minLength: 4)
            HStack(spacing: 2) {
                iconButton("zoom-out", String(localized: "Zoom out")) { stepZoom(1 / 1.25) }
                iconButton("zoom-scan", String(localized: "Fit to window"), selected: zoom == nil) { zoom = nil }
                iconButton("zoom-reset", String(localized: "Actual size in pixels"), selected: zoom == 1) { zoom = 1 }
                iconButton("zoom-in", String(localized: "Zoom in")) { stepZoom(1.25) }
            }.disabled(!canCapture)
        }
        .padding(.horizontal, 9).frame(height: 37)
    }

    private var startingDeviceName: String? {
        guard let starting, let name = devices?.first(where: { $0.id == starting })?.name else { return nil }
        return String(localized: "Starting \(name)…")
    }

    @ViewBuilder private var deviceChoices: some View {
        if let devices, !devices.isEmpty {
            let running = devices.filter(\.isBooted)
            if !running.isEmpty {
                Section("Booted devices") {
                    ForEach(running) { item in
                        Button {
                            selected = item.id
                        } label: {
                            if item.id == selected { Label(item.label, tabler: "check") }
                            else { Text(item.label) }
                        }
                        .disabled(starting != nil || recording.process != nil)
                    }
                }
            }
            let other = devices.filter { !$0.isBooted }
            if !other.isEmpty {
                Menu("Start a device") {
                    ForEach(other) { item in
                        Button(item.label) { start(item) }.disabled(item.state != "Shutdown")
                    }
                }.disabled(starting != nil || recording.process != nil)
            }
        } else {
            Text(devices == nil && inventoryFailure == nil ? String(localized: "Loading devices…") : String(localized: "No devices available"))
        }
        Button("Refresh list") { Task { await refresh() } }
    }

    @ViewBuilder private var stage: some View {
        ZStack {
            if let image, let device, !frameFailed, starting == nil {
                GeometryReader { geometry in
                    ScrollView([.horizontal, .vertical]) {
                        bezel(image: image, device: device, viewport: geometry.size)
                            .padding(compact ? 5 : 10)
                            .frame(minWidth: geometry.size.width, minHeight: geometry.size.height)
                    }
                    .scrollIndicators(zoom == nil ? .hidden : .automatic)
                    .defaultScrollAnchor(.center)
                }
            } else if let inventoryFailure {
                Label(inventoryFailure, tabler: "alert-circle", size: 16).padding(10)
            } else if let startingDeviceName {
                ProgressView(startingDeviceName)
            } else if devices == nil {
                ProgressView("Loading devices…")
            } else if device != nil {
                if frameFailed { Label(String(localized: "Screen unavailable."), tabler: "alert-circle") }
                else { ProgressView("Loading screen…") }
            } else {
                VStack(spacing: 8) {
                    TablerIcon("device-mobile", size: compact ? 24 : 34)
                    Text("No simulators running").font(compact ? .callout : .headline).foregroundStyle(ReviewColor.text)
                    if !compact, devices?.isEmpty == false {
                        Menu("Start a device") { deviceChoices }.fixedSize()
                    }
                }
            }
        }
        .controlSize(.small).foregroundStyle(ReviewColor.muted)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onGeometryChange(for: CGSize.self) { $0.size } action: { viewport = $0 }
    }

    private var actionBar: some View {
        HStack(spacing: 3) {
            if SimulatorReader.homeTool != nil { iconButton("home", String(localized: "Home Screen")) { goHome() } }
            iconButton("rotate-clockwise", String(localized: "Rotate device right")) { rotate() }.disabled(!canCapture)
            iconButton("camera", String(localized: "Save screenshot…")) { capture(.save) }.disabled(!canCapture)
            iconButton(recording.process == nil ? "video" : "player-stop",
                       recording.process == nil ? String(localized: "Record video…") : String(localized: "Stop recording"),
                       selected: recording.process != nil) { toggleRecording() }.disabled(recording.isStopping)
            iconButton("pencil", String(localized: "Annotate a screenshot in Preview…")) { capture(.annotate) }.disabled(!canCapture)
        }
        .padding(4)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
        .overlay { RoundedRectangle(cornerRadius: 12).strokeBorder(ReviewColor.border).allowsHitTesting(false) }
        .shadow(color: .black.opacity(0.13), radius: 5, y: 2)
        .padding(.top, 3).padding(.bottom, 13)
    }

    private func iconButton(_ icon: String, _ title: String, selected: Bool = false,
                            action: @escaping () -> Void) -> some View {
        Button(action: action) {
            TablerIcon(icon, size: 16).frame(width: 27, height: 26)
                .foregroundStyle(selected ? ReviewColor.saffron : ReviewColor.text)
                .background(selected ? ReviewColor.selected : .clear, in: RoundedRectangle(cornerRadius: 6))
                .contentShape(Rectangle())
        }
        .buttonStyle(WorkspaceRowStyle())
        .accessibilityAddTraits(selected ? .isSelected : [])
        .cueTooltip(title).accessibilityLabel(title)
    }

    private var rimRatio: CGFloat { device?.isTablet == true ? 0.053 : 0.028 }

    private func screenSize(of image: CGImage) -> CGSize {
        if liveReady, (image.width > image.height) != liveLandscape {
            return CGSize(width: image.height, height: image.width)
        }
        return CGSize(width: image.width, height: image.height)
    }

    private func fittedScale(for screen: CGSize, in viewport: CGSize) -> CGFloat {
        let margin: CGFloat = compact ? 10 : 20
        let rim = min(screen.width, screen.height) * rimRatio
        return max(0, min((viewport.width - margin) / (screen.width + 2 * rim),
                          (viewport.height - margin) / (screen.height + 2 * rim)))
    }

    private func bezel(image: CGImage, device: LocalSimulator, viewport: CGSize) -> some View {
        let original = screenSize(of: image)
        let fitted = fittedScale(for: original, in: viewport)
        let scale = compact ? fitted : (zoom.map { $0 / displayScale } ?? fitted)
        let size = CGSize(width: original.width * scale, height: original.height * scale)
        let short = min(size.width, size.height)
        let rim = short * rimRatio
        let radius = short * (device.isTablet ? 0.077 : 0.15)
        return Image(decorative: image, scale: 1)
            .resizable()
            .frame(width: size.width, height: size.height)
            .overlay {
                if !liveReady && SimulatorReader.homeTool != nil && !isRotating && !frameFailed && starting == nil {
                    SimulatorTouchSurface { gesture in
                        performInput(device.id) { try await reader.send(gesture, to: device.id, image: original) }
                    }
                    .id("\(device.id)/\(image.width)x\(image.height)")
                    .cueTooltip(String(localized: "Click or scroll the screen. Option-scroll to pan the zoomed preview."))
                }
            }
            .overlay {
                if let url = liveURL, liveTarget == device.id, liveDevice == device.id {
                    SimulatorLiveScreen(deviceID: device.id, url: url, controls: liveControls) { landscape in
                        guard liveTarget == device.id, liveURL == url else { return }
                        liveLandscape = landscape
                    }
                    .id(liveAttempt)
                    .opacity(liveReady ? 1 : 0)
                    .allowsHitTesting(liveReady && !isRotating)
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: max(0, radius - rim)))
            .padding(rim)
            .background(.black, in: RoundedRectangle(cornerRadius: radius))
            .overlay {
                RoundedRectangle(cornerRadius: radius)
                    .strokeBorder(LinearGradient(colors: [.gray, .white.opacity(0.91), .gray, .white.opacity(0.64)],
                                                 startPoint: .topLeading, endPoint: .bottomTrailing),
                                  lineWidth: max(1, rim * 0.16))
            }
            .accessibilityElement(children: .ignore).accessibilityLabel(String(localized: "Screen of \(device.name)"))
    }

    private func stepZoom(_ multiplier: CGFloat) {
        guard let image else { return }
        let current = zoom ?? fittedScale(for: screenSize(of: image), in: viewport) * displayScale
        zoom = min(4, max(0.05, current * multiplier))
    }

    private func rotate() {
        guard let device, !isRotating else { return }
        cancelInput()
        isRotating = true
        let url = liveReady && liveDevice == device.id ? liveURL : nil
        performInput(device.id) {
            try await reader.rotate(device.id)
            if let url { await liveControls.refreshOrientation(at: url) }
        }
    }

    /// Only one command may run. Repeated wheel samples never build a backlog.
    private func performInput(_ target: String, operation: @escaping () async throws -> Void) {
        guard inputTask == nil, target == device?.id else { return }
        let token = UUID()
        inputID = token
        inputNotice = nil
        inputTask = Task {
            do { try await operation() }
            catch is CancellationError {}
            catch let error as SimulatorInputError {
                if !Task.isCancelled && target == device?.id { inputNotice = error.localizedDescription }
            }
            catch { if !Task.isCancelled && target == device?.id { commandFailure = error.localizedDescription } }
            guard inputID == token else { return }
            if isRotating && !liveReady { frame = nil }
            isRotating = false
            frameRevision += 1
            inputTask = nil
            inputID = nil
        }
    }

    private func cancelInput() {
        inputNotice = nil
        inputTask?.cancel()
        inputTask = nil
        inputID = nil
        isRotating = false
    }

    private enum Capture { case copy, save, annotate }

    private func capture(_ mode: Capture) {
        guard let device else { return }
        let destination: URL?
        if mode == .copy { destination = nil }
        else {
            guard let url = saveDestination(type: .png, name: device.name) else { return }
            destination = url
        }
        Task {
            do {
                let data = try await reader.screenshot(device.id, type: "png")
                if let destination {
                    try data.write(to: destination, options: .atomic)
                    if mode == .annotate {
                        guard let app = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.Preview") else {
                            throw MailError(String(localized: "Couldn’t find Preview."))
                        }
                        _ = try await NSWorkspace.shared.open([destination], withApplicationAt: app, configuration: .init())
                    }
                } else {
                    NSPasteboard.general.clearContents()
                    guard NSPasteboard.general.setData(data, forType: .png) else {
                        throw MailError(String(localized: "Couldn’t copy the screenshot."))
                    }
                }
            } catch { commandFailure = error.localizedDescription }
        }
    }

    private func saveDestination(type: UTType, name: String) -> URL? {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [type]
        panel.nameFieldStringValue = name + "." + (type.preferredFilenameExtension ?? "")
        return panel.runModal() == .OK ? panel.url : nil
    }

    private func toggleRecording() {
        if recording.process != nil { recording.stop(); return }
        guard let device, let destination = saveDestination(type: .quickTimeMovie, name: device.name) else { return }
        recording.start(device: device.id, destination: destination)
    }

    private func goHome() {
        guard let device else { return }
        let url = liveReady && liveDevice == device.id ? liveURL : nil
        performInput(device.id) {
            if let url, try await liveControls.sendHome(at: url) { return }
            try Task.checkCancellation()
            try await reader.home(device.id)
        }
    }

    private func refresh() async {
        do {
            let list = try await reader.devices()
            guard !Task.isCancelled else { return }
            devices = list
            let running = list.filter(\.isBooted)
            if !running.contains(where: { $0.id == selected }) {
                recording.stop()
                selected = running.first?.id ?? ""
            }
            inventoryFailure = nil
        } catch {
            guard !Task.isCancelled else { return }
            inventoryFailure = String(localized: "Couldn’t read the simulator list.")
        }
    }

    private func start(_ device: LocalSimulator) {
        starting = device.id
        Task {
            defer { starting = nil }
            do {
                try await reader.boot(device)
                await refresh()
                selected = device.id
            } catch { commandFailure = String(localized: "Starting \(device.name): \(error.localizedDescription)") }
        }
    }
}
