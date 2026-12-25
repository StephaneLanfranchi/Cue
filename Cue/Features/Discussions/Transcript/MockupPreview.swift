import SwiftUI
import WebKit

struct MockupPreview: View {
    let html: String
    @State private var isPresented = false
    @State private var failed = false

    var body: some View {
        Button {
            failed = false
            isPresented = true
        } label: {
            Label(String(localized: "Open Mockup"), tabler: "device-laptop", size: 16)
                .font(.callout.weight(.medium)).padding(.horizontal, 8).frame(minHeight: 32)
        }
        .buttonStyle(WorkspaceRowStyle())
        .sheet(isPresented: $isPresented) {
            VStack(spacing: 0) {
                HStack {
                    Text(String(localized: "Mockup")).font(.headline)
                    Spacer()
                    Button { isPresented = false } label: {
                        TablerIcon("x", size: 16).frame(width: 30, height: 30)
                    }
                    .buttonStyle(WorkspaceRowStyle()).keyboardShortcut(.cancelAction)
                    .accessibilityLabel(String(localized: "Close Preview")).cueTooltip(String(localized: "Close (Esc)"))
                }
                .padding(.horizontal, 16).padding(.vertical, 8)
                ReviewColor.rule
                if failed {
                    Text(String(localized: "Preview unavailable"))
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    MockupWebView(html: html) { failed = true }.id(html)
                }
            }
            .foregroundStyle(ReviewColor.text).background(ReviewColor.panel)
            .cueTooltips()
            .presentationSizing(.page)
        }
    }
}

private struct MockupWebView: NSViewRepresentable {
    let html: String
    let onFailure: () -> Void

    func makeCoordinator() -> MockupDocument { MockupDocument(html: html, onFailure: onFailure) }

    func makeNSView(context: Context) -> WKWebView { context.coordinator.makeWebView() }

    func updateNSView(_ view: WKWebView, context: Context) {}
}

// Serve only this reply. A response header applies the policy before WebKit parses any agent HTML.
@MainActor
final class MockupDocument: NSObject, WKURLSchemeHandler, WKNavigationDelegate {
    // swift-format-ignore: NeverForceUnwrap
    private static let url = URL(string: "cue-mockup://preview/index.html")!
    private let html: String
    private let onFailure: () -> Void

    init(html: String, onFailure: @escaping () -> Void) {
        self.html = html
        self.onFailure = onFailure
    }

    func makeWebView() -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.preferences.javaScriptCanOpenWindowsAutomatically = false
        config.setURLSchemeHandler(self, forURLScheme: "cue-mockup")
        let view = WKWebView(frame: .zero, configuration: config)
        view.navigationDelegate = self
        view.load(URLRequest(url: Self.url))
        return view
    }

    func webView(_ webView: WKWebView, start task: WKURLSchemeTask) {
        let policy = "sandbox allow-scripts allow-forms; default-src 'none'; script-src 'unsafe-inline'; " +
            "style-src 'unsafe-inline'; img-src data:; font-src data:; media-src data:; form-action 'none'; base-uri 'none'"
        guard task.request.url == Self.url,
              let response = HTTPURLResponse(url: Self.url, statusCode: 200, httpVersion: nil, headerFields: [
                "Content-Type": "text/html; charset=utf-8", "Content-Security-Policy": policy
              ]) else {
            task.didFailWithError(URLError(.unsupportedURL))
            return
        }
        task.didReceive(response)
        task.didReceive(Data(html.utf8))
        task.didFinish()
    }

    func webView(_ webView: WKWebView, stop task: WKURLSchemeTask) {}

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) { onFailure() }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        if (error as NSError).code != NSURLErrorCancelled { onFailure() }
    }

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        // Allow this document and its fragment links. All other destinations stay outside the preview.
        let destination = action.request.url?.absoluteString.components(separatedBy: "#").first
        decisionHandler(action.targetFrame?.isMainFrame == true && destination == Self.url.absoluteString
                        && !action.shouldPerformDownload ? .allow : .cancel)
    }
}
