import SwiftUI
import WebKit

/// FBSimulatorVideo draws the screen over RocketSim’s interactive local preview.
struct SimulatorLiveScreen: NSViewRepresentable {
    let deviceID: String
    let url: URL
    let controls: Controls
    let report: (Bool?) -> Void // nil = no live frame, otherwise the interface's landscape state

    @MainActor
    final class Controls {
        fileprivate weak var view: WKWebView?

        func sendHome(at url: URL) async throws -> Bool {
            guard let view, view.url == url else { return false }
            let sent = try await view.callAsyncJavaScript("""
                const button = document.querySelector('[data-button="home"]');
                if (!button || typeof inputSocket === 'undefined' ||
                    inputSocket?.readyState !== WebSocket.OPEN) return false;
                button.click();
                return true;
                """, arguments: [:], in: nil, contentWorld: .page)
            return sent as? Bool == true
        }

        func refreshOrientation(at url: URL) async {
            // Let iOS apply the rotation, then ask for its actual interface orientation.
            // A new perception subscription includes current state without interrupting video or touch.
            try? await Task.sleep(for: .milliseconds(160))
            guard !Task.isCancelled, let view, view.url == url else { return }
            _ = try? await view.callAsyncJavaScript("""
                if (typeof connectPerceptionSocket !== 'function' || typeof reviewState === 'undefined') return;
                const socket = reviewState.perceptionSocket;
                if (socket?.readyState !== WebSocket.OPEN) return;
                socket.addEventListener('close', () => {
                    if (!reviewState.perceptionSocket) connectPerceptionSocket();
                }, {once:true});
                socket.close();
                """, arguments: [:], in: nil, contentWorld: .page)
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(url: url, report: report) }

    func makeNSView(context: Context) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        let scripts = configuration.userContentController
        scripts.add(context.coordinator, contentWorld: .defaultClient, name: "cueDisplay")
        scripts.add(context.coordinator, contentWorld: .page, name: "cuePointer")
        scripts.addUserScript(WKUserScript(source: Self.embed, injectionTime: .atDocumentEnd,
                                           forMainFrameOnly: true, in: .defaultClient))
        scripts.addUserScript(WKUserScript(source: Self.mouseGestures, injectionTime: .atDocumentEnd,
                                           forMainFrameOnly: true, in: .page))
        let view = DisplayWebView(frame: .zero, configuration: configuration)
        let video = SimulatorVideoView(frame: view.bounds)
        video.autoresizingMask = [.width, .height]
        view.addSubview(video, positioned: .above, relativeTo: nil)
        context.coordinator.video = video
        video.start(deviceID: deviceID)
        controls.view = view
        view.navigationDelegate = context.coordinator
        view.setAccessibilityLabel(String(localized: "Interactive simulator screen"))
        view.load(URLRequest(url: url))
        return view
    }

    func updateNSView(_ view: WKWebView, context: Context) { context.coordinator.report = report }

    static func dismantleNSView(_ view: WKWebView, coordinator: Coordinator) {
        coordinator.stopPointer()
        view.configuration.userContentController.removeScriptMessageHandler(forName: "cuePointer", contentWorld: .page)
        coordinator.video?.stop()
        coordinator.report = { _ in }
        view.navigationDelegate = nil
        view.configuration.userContentController.removeScriptMessageHandler(forName: "cueDisplay", contentWorld: .defaultClient)
        view.stopLoading()
        view.loadHTMLString("", baseURL: nil)
    }

    private final class DisplayWebView: WKWebView {
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

        override func scrollWheel(with event: NSEvent) {
            if event.modifierFlags.contains(.option) { nextResponder?.scrollWheel(with: event) }
            else if event.momentumPhase.isEmpty { super.scrollWheel(with: event) }
        }
    }

    final class Coordinator: NSObject, WKScriptMessageHandler, WKNavigationDelegate {
        private var pointer: SimulatorPointerChannel?
        private var navigationID = UUID()

        func stopPointer() {
            navigationID = UUID()
            pointer?.stop()
            pointer = nil
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            stopPointer()
            let id = navigationID
            // Use the authenticated /input endpoint provided by this exact local preview.
            webView.evaluateJavaScript("typeof inputSocket !== 'undefined' && inputSocket?.url") { [weak self, weak webView] value, _ in
                guard let self, let webView, navigationID == id, webView.url == url,
                      let string = value as? String, let endpoint = URL(string: string),
                      endpoint.scheme == "ws", endpoint.host == url.host, endpoint.port == url.port,
                      endpoint.path == "/input", endpoint.user == nil, endpoint.password == nil else { return }
                let channel = SimulatorPointerChannel(endpoint: endpoint) { [weak self, weak webView] ready in
                    DispatchQueue.main.async {
                        guard let self, let webView, self.navigationID == id else { return }
                        webView.evaluateJavaScript("window.cueSetPointerReady?.(\(ready))")
                    }
                }
                pointer = channel
                channel.start()
            }
        }

        weak var video: SimulatorVideoView?
        let url: URL
        var report: (Bool?) -> Void
        init(url: URL, report: @escaping (Bool?) -> Void) { self.url = url; self.report = report }

        func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
            guard message.frameInfo.isMainFrame, message.frameInfo.request.url == url else { return }
            if message.name == "cuePointer" {
                guard let payload = message.body as? [String: Any], let name = payload["action"] as? String,
                      let action = SimulatorPointerChannel.Action(rawValue: name),
                      let x = payload["x"] as? Double, let y = payload["y"] as? Double,
                      x.isFinite, y.isFinite, x >= 0, y >= 0 else { return }
                pointer?.send(action, at: CGPoint(x: x, y: y))
                return
            }
            guard let value = message.body as? String else { return }
            let landscape: Bool? = value == "offline" ? nil : value == "landscape"
            video?.setInterfaceLandscape(landscape)
            report(landscape)
        }

        func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                     decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
            decisionHandler(action.request.url == url && action.targetFrame?.isMainFrame == true ? .allow : .cancel)
        }

        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) { report(nil) }
        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) { report(nil) }
        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
            stopPointer()
            report(nil)
            webView.load(URLRequest(url: url))
        }
    }

    // Use the preview's coordinate conversion and input transport. Short mouse clicks can be sent
    // as one tap. A drag or a hold needs a continuous contact on the simulated screen.
    private static let mouseGestures = """
    (() => {
      const screen = document.querySelector('#screen');
      if (!screen || typeof point !== 'function' || typeof input !== 'function' ||
          typeof beginTouch !== 'function' || typeof moveTouch !== 'function' ||
          typeof endTouch !== 'function' || typeof interfacePointSize !== 'function') return;
      let press, holdTimer, dragFrame, wheelPoint, wheelOrigin, wheelFrame, wheelTimer;
      let pointerReady = false, nativeWheel = false;
      window.cueSetPointerReady = ready => {
        if (!ready && pointerReady) {
          // End a contact on the preview's original connection if the native channel drops.
          if (wheelPoint && nativeWheel) { endTouch(wheelPoint); wheelPoint = null; }
          if (press?.native) {
            if (press.down) endTouch(press.last);
            press = null;
          }
        }
        pointerReady = ready;
      };
      function nativeInput(action, position) {
        window.webkit.messageHandlers.cuePointer.postMessage({action, ...position});
      }
      function pressInput(action, position) {
        if (press.native) nativeInput(action, position);
        else input({action, ...position});
      }
      function consume(event) { event.preventDefault(); event.stopImmediatePropagation(); }
      function trackingAllowed() {
        return typeof info !== 'undefined' && info && !isViewingHistory() && !reviewState.inspectMode;
      }
      function finishWheel() {
        clearTimeout(wheelTimer);
        if (!wheelPoint) return;
        if (wheelFrame) { cancelAnimationFrame(wheelFrame); moveTouch(wheelPoint); wheelFrame = 0; }
        if (nativeWheel) nativeInput('wheelUp', wheelPoint);
        else endTouch(wheelPoint);
        wheelPoint = null;
      }
      screen.addEventListener('wheel', event => {
        if (!trackingAllowed() || event.altKey) return;
        consume(event);
        if (press) return;
        const size = interfacePointSize();
        const unit = event.deltaMode === 1 ? 16 : event.deltaMode === 2 ? size.height : 1;
        // Convert vertical page travel to a simulator swipe using this device event's direction.
        const dx = -event.deltaX * unit;
        const dy = (event.webkitDirectionInvertedFromDevice ? event.deltaY : -event.deltaY) * unit;
        if (wheelPoint) {
          // Restart at the cursor when the finger runs out of travel during a long scroll.
          const reachesEdge = (value, delta, limit, origin) =>
            (value+delta > limit-4 || value+delta < 4) && (value-origin)*Math.sign(delta) > 12;
          if (reachesEdge(wheelPoint.x,dx,size.width,wheelOrigin.x) ||
              reachesEdge(wheelPoint.y,dy,size.height,wheelOrigin.y)) finishWheel();
        }
        if (!wheelPoint) {
          wheelOrigin = wheelPoint = point(event);
          nativeWheel = pointerReady;
          if (nativeWheel) nativeInput('wheelDown', wheelPoint);
          else beginTouch(wheelPoint);
        }
        wheelPoint = {
          x:Math.max(4, Math.min(size.width-4, wheelPoint.x+dx)),
          y:Math.max(4, Math.min(size.height-4, wheelPoint.y+dy))
        };
        if (nativeWheel) nativeInput('wheelMove', wheelPoint);
        else if (!wheelFrame) wheelFrame = requestAnimationFrame(() => { wheelFrame = 0; moveTouch(wheelPoint); });
        clearTimeout(wheelTimer);
        wheelTimer = setTimeout(finishWheel,45);
      }, {capture:true,passive:false});

      function beginPress() {
        if (!press || press.down) return;
        clearTimeout(holdTimer);
        press.down = true;
        pressInput('touchDown', press.origin);
      }
      function dragPoint(event) {
        // Reverse vertical swipe travel around the press, before RocketSim clamps it to the display.
        return point({clientX:event.clientX, clientY:press.y - (event.clientY - press.y)});
      }
      function flushDrag() {
        if (!press?.pending) return;
        pressInput('touchMove', press.last);
        press.pending = false;
      }
      function sampleDrag() {
        dragFrame = 0;
        if (!press?.pending) return;
        flushDrag();
        dragFrame = requestAnimationFrame(sampleDrag);
      }
      function cancelPress() {
        clearTimeout(holdTimer);
        cancelAnimationFrame(dragFrame);
        dragFrame = 0;
        flushDrag();
        if (press?.down) pressInput('touchUp', press.last);
        press = null;
      }
      screen.addEventListener('pointerdown', event => {
        if (!trackingAllowed() || event.pointerType !== 'mouse' || event.button !== 0 || event.altKey) return;
        consume(event);
        finishWheel();
        cancelPress();
        const origin = point(event);
        press = {native:pointerReady, id:event.pointerId, x:event.clientX, y:event.clientY, origin, last:origin, down:false};
        screen.setPointerCapture(event.pointerId);
        screen.closest('#stage')?.focus({preventScroll:true});
        holdTimer = setTimeout(beginPress,160);
      }, true);
      screen.addEventListener('pointermove', event => {
        if (!press || event.pointerId !== press.id) return;
        consume(event);
        if (!press.down && Math.hypot(event.clientX-press.x,event.clientY-press.y) < 3) return;
        beginPress();
        press.last = dragPoint(event);
        press.pending = true;
        if (!dragFrame) sampleDrag();
      }, true);
      screen.addEventListener('pointerup', event => {
        if (!press || event.pointerId !== press.id || event.button !== 0) return;
        consume(event);
        clearTimeout(holdTimer);
        if (!press.down && Math.hypot(event.clientX-press.x,event.clientY-press.y) >= 3) beginPress();
        if (press.down) {
          const destination = dragPoint(event);
          if (destination.x !== press.last.x || destination.y !== press.last.y) press.pending = true;
          press.last = destination;
          cancelPress();
        } else { pressInput('tap', point(event)); }
        press = null;
      }, true);
      for (const type of ['pointercancel','lostpointercapture']) {
        screen.addEventListener(type,event => { if (press?.id === event.pointerId) cancelPress(); },true);
      }
      window.addEventListener('blur', () => { finishWheel(); cancelPress(); });

      // Bound the preview client's typing delay while retaining its key and shortcut handling.
      if (typeof flushText === 'function' && typeof textBuffer === 'string') {
        let textDeadline;
        function sendBufferedText() {
          clearTimeout(textDeadline);
          textDeadline = 0;
          if (textBuffer) flushText();
        }
        screen.closest('#stage')?.addEventListener('keydown', event => {
          if (event.defaultPrevented && !event.isComposing && textBuffer && !textDeadline)
            textDeadline = setTimeout(sendBufferedText, 12);
        });
        window.addEventListener('pointerdown', sendBufferedText, true);
        window.addEventListener('blur', sendBufferedText);
      }
    })();
    """

    // Cue supplies the bezel and menus around RocketSim's rotating display.
    private static let embed = """
    (() => {
      const screen = document.querySelector('#screen'), stage = document.querySelector('#stage');
      const status = document.querySelector('#stream-status-dot');
      if (!screen || !stage || !status) return;
      const style = document.createElement('style');
      style.textContent = `
        body > :not(main):not(#connection), main aside, #device-column > :not(#stage),
        #stage #device > :not(#screen) { display:none!important }
        body, main, #preview-layout, #device-column, #stage {
          margin:0!important; padding:0!important; width:100vw!important; height:100vh!important;
          min-width:0!important; min-height:0!important; overflow:hidden!important; background:#111!important;
        }
        #stage { position:relative!important; }
        #stage #device { position:absolute!important; left:50%!important; top:50%!important;
          translate:-50% -50%!important; width:100vw!important; height:100vh!important; max-width:none!important; }
        #stage.quarter-turn #device { width:100vh!important; height:100vw!important; }
        #stage #device #screen { position:absolute!important; inset:0!important; width:100%!important;
          height:100%!important; max-height:none!important; border-radius:0!important; }
      `;
      document.head.appendChild(style);
      let last, width = screen.naturalWidth, height = screen.naturalHeight;
      function update() {
        const ready = width > 0 && status.classList.contains('connected');
        const landscape = (width > height) !== stage.classList.contains('quarter-turn');
        const next = ready ? (landscape ? 'landscape' : 'portrait') : 'offline';
        if (last !== next) { last = next; window.webkit.messageHandlers.cueDisplay.postMessage(next); }
      }
      const observer = new MutationObserver(update);
      for (const node of [stage,status]) observer.observe(node,{attributes:true,attributeFilter:['class']});
      screen.addEventListener('load', () => {
        width = screen.naturalWidth;
        height = screen.naturalHeight;
        update();
      });
      update();
    })();
    """
}
