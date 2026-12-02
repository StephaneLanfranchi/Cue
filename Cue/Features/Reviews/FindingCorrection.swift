import Darwin
import SwiftUI

private struct CorrectionSnapshot: Decodable {
    struct Check: Decodable {
        let name, expression: String
        let before, after: Int?
        let beforeOutput, afterOutput: String?

        func result(_ code: Int?) -> String {
            guard let code else { return String(localized: "Pending") }
            if code == 0 { return String(localized: "Passed") }
            return code < 0 ? String(localized: "Signal \(-code)") : String(localized: "Failed (\(code))")
        }
    }

    let status: String
    let pid: Int32?
    let author, reviewer, file, diff, review, error: String?
    let tests: [Check]?
    let approved: Bool?

    var working: Bool { ["preparing", "testing", "reviewing", "applying"].contains(status) }
    var interrupted: Bool {
        guard working, let pid else { return false }
        return kill(pid, 0) == -1 && errno == ESRCH
    }

    var title: String {
        switch status {
        case "preparing": return String(localized: "Preparing fix")
        case "testing": return String(localized: "Running tests")
        case "reviewing": return String(localized: "Review in progress")
        case "ready": return String(localized: "Awaiting approval")
        case "applied": return String(localized: "Fix applied")
        case "applying": return String(localized: "Applying fix")
        case "blocked": return String(localized: "Fix needs review")
        default: return String(localized: "Fix interrupted")
        }
    }
}

struct FindingCorrection: View {
    @Environment(CaffeineMode.self) private var caffeine
    @Environment(\.caffeineLocation) private var location
    let runID: String
    let index: Int
    @State private var snapshot: CorrectionSnapshot?
    @State private var interrupted = false
    @State private var worker: Process?
    @State private var error: String?
    @State private var confirmApply = false
    @State private var showDiff = false
    @State private var showTests = false
    @State private var refresh = 0

    private var file: URL {
        URL.applicationSupportDirectory.appending(path: "Cue/Corrections/\(runID)-\(index)/state.json")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            if let snapshot {
                ReviewColor.rule
                HStack(alignment: .firstTextBaseline, spacing: 7) {
                    let icon = snapshot.status == "applied" ? "circle-check" : "file-diff"
                    Label(interrupted ? String(localized: "Fix interrupted") : snapshot.title, tabler: icon, size: 15)
                        .font(.headline).foregroundStyle(snapshot.status == "ready" ? ReviewColor.saffron : ReviewColor.text)
                    if snapshot.working && !interrupted { ProgressView().controlSize(.small) }
                }
                if let author = snapshot.author, let reviewer = snapshot.reviewer {
                    HStack(spacing: 12) {
                        AgentIdentityLabel(source: author, title: String(localized: "Fix · \(author)"))
                        AgentIdentityLabel(source: reviewer, title: String(localized: "Review · \(reviewer)"))
                    }
                        .font(.caption).foregroundStyle(ReviewColor.muted)
                }
                if let diff = snapshot.diff {
                    DisclosureGroup(String(localized: "Proposed change"), isExpanded: $showDiff) {
                        ScrollView(.horizontal) {
                            Text(verbatim: diff).font(.caption.monospaced()).textSelection(.enabled).padding(8)
                        }.background(ReviewColor.code).foregroundStyle(ReviewColor.codeInk)
                    }
                }
                if let tests = snapshot.tests {
                    let done = tests.compactMap(\.after)
                    let heading = done.count == tests.count ? String(localized: "Targeted tests · \(done.filter { $0 == 0 }.count)/\(tests.count) passed") : String(localized: "Targeted tests")
                    DisclosureGroup(heading, isExpanded: $showTests) {
                        VStack(alignment: .leading, spacing: 9) {
                            Text("The same test was compiled with swiftc for both versions of the file.")
                                .foregroundStyle(ReviewColor.muted)
                            ForEach(tests.indices, id: \.self) { i in
                                let test = tests[i]
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(test.name).fontWeight(.medium)
                                    Text(test.expression).font(.caption.monospaced()).textSelection(.enabled)
                                    Text(String(localized: "Before · \(test.result(test.before))     After · \(test.result(test.after))"))
                                    if let output = test.beforeOutput { log(String(localized: "Before"), output) }
                                    if let output = test.afterOutput { log(String(localized: "After"), output) }
                                }
                            }
                        }.frame(maxWidth: .infinity, alignment: .leading).padding(.vertical, 5)
                    }
                }
                if let review = snapshot.review {
                    Text(snapshot.approved == true ? String(localized: "Approved by \(snapshot.reviewer ?? String(localized: "the other agent"))") : String(localized: "Concerns raised by \(snapshot.reviewer ?? String(localized: "the other agent"))"))
                        .font(.subheadline.weight(.semibold))
                    MarkdownParagraph(value: review).textSelection(.enabled).foregroundStyle(ReviewColor.body)
                }
                if let detail = snapshot.error { Text(detail).textSelection(.enabled).foregroundStyle(ReviewColor.body) }
                if snapshot.status == "ready" || (snapshot.status == "applying" && interrupted) {
                    Button("Approve and apply…") { confirmApply = true }
                } else if ["failed", "blocked"].contains(snapshot.status) || interrupted {
                    Button("Resume fix") { launch("prepare") }
                }
            } else {
                Button("Fix and request review") { launch("prepare") }
            }
            if let error { Text(error).font(.caption).foregroundStyle(.red) }
        }
        .font(.callout)
        .disabled(worker?.isRunning == true && snapshot == nil)
        .task(id: refresh) { await observe() }
        .alert("Apply this fix?", isPresented: $confirmApply) {
            Button("Cancel", role: .cancel) {}
            Button("Apply") { launch("apply") }
        } message: { Text(String(localized: "Cue will replace the reviewed version of \(snapshot?.file ?? String(localized: "this file")) with the proposed change.")) }
    }

    private func log(_ label: String, _ output: String) -> some View {
        Text(verbatim: label + " · " + output).font(.caption.monospaced())
            .foregroundStyle(ReviewColor.muted).textSelection(.enabled)
    }

    private func launch(_ action: String) {
        guard worker?.isRunning != true else { return }
        guard let helper = Bundle.main.url(forResource: "finding_correction", withExtension: "py") else {
            error = String(localized: "The fix component is missing from Cue.")
            return
        }
        let proc = Process()
        proc.arguments = ["-IB", helper.path, action, runID, String(index)]
        var environment = LocalMail.processEnvironment
        environment["PATH"] = LocalMail.executablePath
        proc.environment = environment
        proc.standardInput = FileHandle.nullDevice
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        do {
            proc.executableURL = try LocalMail.python.get()
            try proc.run()
            worker = proc
            if let location { caffeine.trackCorrection(proc, in: location) }
            error = nil
            refresh += 1
        } catch { self.error = error.localizedDescription }
    }

    private func observe() async {
        var lastRead: Date?
        while !Task.isCancelled {
            do {
                let url = file
                let updated = try url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
                if updated != lastRead {
                    let value = try await Task.detached(priority: .utility) {
                        try JSONDecoder().decode(CorrectionSnapshot.self, from: Data(contentsOf: url))
                    }.value
                    guard !Task.isCancelled else { return }
                    snapshot = value
                    lastRead = updated
                }
            } catch let failure as CocoaError where [.fileNoSuchFile, .fileReadNoSuchFile].contains(failure.code) {
                // A finding without a proposal has no state file yet.
            } catch { self.error = String(localized: "Couldn’t read the fix · \(error.localizedDescription)") }
            interrupted = snapshot?.interrupted ?? false
            if let worker, !worker.isRunning {
                if worker.terminationStatus != 0 && snapshot?.error == nil { error = String(localized: "The fix was interrupted.") }
                self.worker = nil
            }
            do { try await Task.sleep(for: .seconds(snapshot?.working == true || worker != nil ? 0.6 : 3)) }
            catch { return }
        }
    }
}
