import SwiftUI
import WebKit

struct WorkspaceBrowser: View {
    @Binding var requestedURL: URL?
    @StateObject private var session = BrowserSession()
    @State private var address = ""
    @State private var canGoBack = false
    @State private var canGoForward = false
    @State private var isLoading = false
    @FocusState private var editsAddress: Bool

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                navigationButton("arrow-left", String(localized: "Previous page")) { session.webView.goBack() }
                    .disabled(!canGoBack)
                navigationButton("arrow-right", String(localized: "Next page")) { session.webView.goForward() }
                    .disabled(!canGoForward)
                TextField("Web address", text: $address, prompt: Text("URL or localhost:3000"))
                    .textFieldStyle(.roundedBorder)
                    .focused($editsAddress)
                    .onSubmit {
                        if session.open(address) { editsAddress = false }
                    }
                navigationButton(isLoading ? "x" : "reload", isLoading ? String(localized: "Stop") : String(localized: "Reload")) {
                    if isLoading {
                        session.webView.stopLoading()
                    } else {
                        _ = session.open(address)
                    }
                }
                .disabled(!isLoading && address.isEmpty)
            }
            .padding(8)
            Divider()
            if let message = session.errorMessage {
                Label(message, tabler: "alert-circle", size: 15)
                    .font(.callout)
                    .foregroundStyle(ReviewColor.saffron)
                    .textSelection(.enabled)
                    .padding(8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Divider()
            }
            BrowserPage(webView: session.webView)
        }
        .onChange(of: requestedURL, initial: true) { _, url in
            guard let url else { return }
            address = url.absoluteString
            _ = session.open(address)
            requestedURL = nil
        }
        .onReceive(session.webView.publisher(for: \.canGoBack)) { canGoBack = $0 }
        .onReceive(session.webView.publisher(for: \.canGoForward)) { canGoForward = $0 }
        .onReceive(session.webView.publisher(for: \.isLoading)) { isLoading = $0 }
        .onReceive(session.webView.publisher(for: \.url)) { url in
            if let url, !editsAddress { address = url.absoluteString }
        }
    }

    private func navigationButton(_ icon: String, _ label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            TablerIcon(icon, size: 16).frame(width: 28, height: 28)
        }
        .buttonStyle(WorkspaceRowStyle())
        .accessibilityLabel(label)
        .cueTooltip(label)
    }
}

private struct BrowserPage: NSViewRepresentable {
    let webView: WKWebView

    func makeNSView(context: Context) -> WKWebView { webView }
    func updateNSView(_ webView: WKWebView, context: Context) {}

    static func dismantleNSView(_ webView: WKWebView, coordinator: ()) {
        webView.stopLoading()
    }
}

@MainActor
private final class BrowserSession: NSObject, ObservableObject, WKNavigationDelegate {
    let webView = WKWebView()
    @Published private(set) var errorMessage: String?

    override init() {
        super.init()
        webView.navigationDelegate = self
        webView.allowsBackForwardNavigationGestures = true
    }

    func open(_ address: String) -> Bool {
        let value = address.trimmingCharacters(in: .whitespacesAndNewlines)
        let scheme = URLComponents(string: value)?.scheme?.lowercased()
        let hasWebScheme = scheme == "http" || scheme == "https"
        guard var components = URLComponents(string: hasWebScheme ? value : "https://" + value),
              let host = components.host, !host.isEmpty,
              hasWebScheme || scheme == nil || components.port != nil,
              components.port.map({ (1...65535).contains($0) }) != false else {
            errorMessage = String(localized: "Enter a valid HTTP or HTTPS address.")
            return false
        }
        if !hasWebScheme && (host.lowercased() == "localhost" || host == "127.0.0.1" || host == "[::1]") {
            components.scheme = "http"
        }
        guard let url = components.url else {
            errorMessage = String(localized: "This web address is invalid.")
            return false
        }
        errorMessage = nil
        if url == webView.url {
            webView.reload()
        } else {
            webView.load(URLRequest(url: url))
        }
        return true
    }

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        guard action.targetFrame?.isMainFrame != false else {
            decisionHandler(.allow)
            return
        }
        guard let scheme = action.request.url?.scheme?.lowercased(), ["http", "https"].contains(scheme) else {
            decisionHandler(.cancel)
            errorMessage = String(localized: "Only HTTP and HTTPS pages can open here.")
            return
        }
        if action.targetFrame == nil {
            decisionHandler(.cancel)
            webView.load(action.request)
        } else {
            errorMessage = nil
            decisionHandler(.allow)
        }
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        show(error)
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        show(error)
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        errorMessage = String(localized: "The page stopped responding. Reload it to continue browsing.")
    }

    private func show(_ error: Error) {
        let failure = error as NSError
        guard failure.domain != NSURLErrorDomain || failure.code != NSURLErrorCancelled else { return }
        errorMessage = failure.localizedDescription
    }
}
