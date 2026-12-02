import SwiftUI
import UniformTypeIdentifiers

struct SimulatorDeviceMenu: View {
    let deviceID: String?
    let run: ([String], String, Double) async throws -> Data
    let reportFailure: (String) -> Void

    @State private var busy = false
    @State private var slowAnimations: Bool?

    var body: some View {
        Menu("Device") {
            Menu("Appearance") {
                Button("Light") { setAppearance("light") }
                Button("Dark") { setAppearance("dark") }
                Button("Toggle") { setAppearance(nil) }
            }
            Menu("Keyboard") {
                Button("Show onscreen keyboard") { perform(showKeyboard) }
            }
            Button("Add photos, videos, or files…", action: importMedia)
            Toggle("Slow animations", isOn: Binding(
                get: { slowAnimations == true },
                set: { enabled in
                    perform { id in
                        let key = Self.slowAnimationKey
                        _ = try await simctl(["spawn", id, "notifyutil", "-s", key, enabled ? "1" : "0", "-p", key])
                        slowAnimations = try await readSlowAnimations(id)
                    }
                }
            )).disabled(slowAnimations == nil)
            Menu("Status bar") {
                Button("Live") { perform { _ = try await simctl(["status_bar", $0, "clear"]) } }
                Button("9:41") {
                    perform { id in
                        // A time-only override otherwise retains the previous battery and network values.
                        _ = try await simctl(["status_bar", id, "clear"])
                        _ = try await simctl(["status_bar", id, "override", "--time", "9:41"])
                    }
                }
                Button("9:41, full battery and signal") {
                    perform { id in
                        _ = try await simctl(["status_bar", id, "override", "--time", "9:41",
                                              "--dataNetwork", "wifi", "--wifiMode", "active", "--wifiBars", "3",
                                              "--cellularMode", "active", "--cellularBars", "4",
                                              "--batteryState", "charged", "--batteryLevel", "100"])
                    }
                }
            }
        }
        .fixedSize()
        .disabled(deviceID == nil || busy)
        .task(id: deviceID) {
            slowAnimations = nil
            guard let deviceID else { return }
            let enabled = try? await readSlowAnimations(deviceID)
            if !Task.isCancelled { slowAnimations = enabled }
        }
    }

    private func perform(_ action: @escaping (String) async throws -> Void) {
        guard let deviceID, !busy else { return }
        busy = true
        Task {
            defer { busy = false }
            do { try await action(deviceID) }
            catch { reportFailure(error.localizedDescription) }
        }
    }

    private func simctl(_ arguments: [String], timeout: Double = 25) async throws -> String {
        let data = try await run(arguments, "/usr/bin/xcrun", timeout)
        return String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func setAppearance(_ style: String?) {
        perform { id in
            let arguments = ["ui", id, "appearance"]
            let next: String
            if let style { next = style }
            else {
                switch try await simctl(arguments) {
                case "light": next = "dark"
                case "dark": next = "light"
                default: throw MailError(String(localized: "Couldn’t determine the simulator’s appearance."))
                }
            }
            _ = try await simctl(arguments + [next])
        }
    }

    private func importMedia() {
        let panel = NSOpenPanel()
        panel.message = String(localized: "Choose photos, videos, or vCard contact files (.vcf).")
        panel.allowedContentTypes = [.image, .movie, .vCard]
        panel.allowsMultipleSelection = true
        guard panel.runModal() == .OK else { return }
        let paths = panel.urls.map(\.path)
        perform { _ = try await simctl(["addmedia", $0] + paths, timeout: 120) }
    }

    private static let slowAnimationKey = "com.apple.UIKit.SimulatorSlowMotionAnimationState"

    private func readSlowAnimations(_ id: String) async throws -> Bool {
        let key = Self.slowAnimationKey
        switch try await simctl(["spawn", id, "notifyutil", "-g", key]) {
        case key + " 0": return false
        case key + " 1": return true
        default: throw MailError(String(localized: "Couldn’t read the simulator’s slow animation setting."))
        }
    }

    private func showKeyboard(_ id: String) async throws {
        // simctl has no keyboard command. Isolate CoreSimulator's version-dependent selector
        // in a separate process and address the selected device in the active Xcode installation.
        let data = try await run(["-p"], "/usr/bin/xcode-select", 8)
        let developerDirectory = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        let script = """
            function run(argv) {
                ObjC.import("Foundation");
                const bundle = $.NSBundle.bundleWithPath("/Library/Developer/PrivateFrameworks/CoreSimulator.framework");
                if (!bundle.load) throw Error("CoreSimulator");
                const context = $.NSClassFromString("SimServiceContext").sharedServiceContextForDeveloperDirError(argv[1], null);
                const devices = context.defaultDeviceSetWithError(null).devicesByUDID;
                const device = devices.objectForKey($.NSUUID.alloc.initWithUUIDString(argv[0]));
                if (!device.respondsToSelector("setHardwareKeyboardEnabled:keyboardType:error:") ||
                    !device.setHardwareKeyboardEnabledKeyboardTypeError(false, 0, null)) throw Error("Keyboard");
            }
            """
        do { _ = try await run(["-l", "JavaScript", "-e", script, id, developerDirectory], "/usr/bin/osascript", 8) }
        catch { throw MailError(String(localized: "This version of Xcode can’t enable the onscreen keyboard.")) }
    }
}
