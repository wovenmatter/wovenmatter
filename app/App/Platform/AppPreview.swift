import AppKit
import WebKit
import WovenProtocol

/// Carries out `preview_html` for an app: renders it the way the library shows
/// it (the same document, content security policy, state bridge and web view
/// configuration) on the state it is given, in a transparent window off the
/// screen, which media needs in order to load. What the app saves stays in this
/// preview and comes back with the image. Its dialogs are answered and its
/// downloads and file pickers refused, each logged, so a preview never asks the
/// person anything.
@MainActor final class AppPreview: NSObject, WKNavigationDelegate, WKScriptMessageHandler, WKScriptMessageHandlerWithReply,
    WKUIDelegate {
    static let loadLimit = Duration.seconds(15)
    static let scriptLimit = 10
    /// The longest a preview runs; the server waits 90 seconds for the answer.
    static let runLimit = Duration.seconds(45)

    private var document = NoteDocument(kind: .html)
    private let token = UUID().uuidString
    private var consoleMessages: [[String: String]] = []
    private var consoleBytes = 0
    /// Per key, the request that last landed and the version it left.
    private var landed: [String: (requestID: String, version: Int)] = [:]
    private var waiter: CheckedContinuation<Bool, Never>?
    private weak var webView: WKWebView?
    private var stuck = false

    /// Reports the page's console, errors and refused loads. A page off the
    /// screen gets no animation frames, so they come from a timer instead.
    private static let observer = """
    (() => {
      const post = (level, text) => { try { webkit.messageHandlers.wovenAppPreview.postMessage({level, text: String(text)}); } catch (_) {} };
      const show = value => {
        if (typeof value === 'string') return value;
        if (value instanceof Error) return value.name + ': ' + value.message;
        try { return JSON.stringify(value); } catch (_) { return String(value); }
      };
      for (const level of ['log', 'info', 'warn', 'error', 'debug']) {
        const original = console[level];
        console[level] = (...values) => { post(level, values.map(show).join(' ')); return original.apply(console, values); };
      }
      addEventListener('error', event => post('error', (event.message || 'Error loading ' + (event.target && (event.target.src || event.target.href) || 'a resource'))), true);
      addEventListener('unhandledrejection', event => post('error', 'Unhandled rejection: ' + show(event.reason)));
      document.addEventListener('securitypolicyviolation', event => post('error', 'Blocked by the app policy (' + event.violatedDirective + '): '
        + String(event.blockedURI).slice(0, 200) + '. An app loads nothing over the network: embed it.'));
      addEventListener('wovenartifacterror', event => post('error', 'App state: ' + event.detail.message));
      if (document.visibilityState === 'hidden') {
        let next = 0;
        const frames = new Map();
        window.requestAnimationFrame = callback => {
          const handle = ++next;
          frames.set(handle, setTimeout(() => { frames.delete(handle); callback(performance.now()); }, 16));
          return handle;
        };
        window.cancelAnimationFrame = handle => { clearTimeout(frames.get(handle)); frames.delete(handle); };
      }
    })();
    """

    /// Keeps a preview silent in every frame: media elements play muted and
    /// audio contexts stay suspended, their clocks still.
    private static let silence = """
    (() => {
      const play = HTMLMediaElement.prototype.play;
      HTMLMediaElement.prototype.play = function () { this.muted = true; return play.call(this); };
      for (const name of ['AudioContext', 'webkitAudioContext']) {
        const Original = window[name];
        if (typeof Original !== 'function') continue;
        const Silent = class extends Original {
          constructor(...values) { super(...values); super.suspend().catch(() => {}); }
          resume() { return Promise.resolve(); }
        };
        Object.defineProperty(window, name, { value: Silent, configurable: true, writable: true });
      }
    })();
    """

    func run(_ arguments: JSONValue) async -> ToolResult {
        guard let html = arguments["html"]?.string,
              let width = arguments["width"]?.int, (240...1600).contains(width),
              let height = arguments["height"]?.int, (200...2000).contains(height),
              let appearance = arguments["appearance"]?.string, ["light", "dark"].contains(appearance) else {
            return .error("Give the app's HTML, a width from 240 to 1600, a height from 200 to 2000 and an appearance of light or dark.")
        }
        let script = arguments["script"]?.string ?? ""
        let state = (arguments["state"]).flatMap { try? $0.decode(ArtifactStateSnapshot.self) } ?? .empty
        document.artifactState = state.versions.reduce(into: [:]) { entries, version in
            entries[version.key] = ArtifactStateEntry(value: state.values[version.key], version: version.value, updatedAt: "")
        }

        let configuration = AppWebRuntime.configuration()
        let controller = configuration.userContentController
        controller.add(self, name: "wovenArtifactState")
        controller.add(self, name: "wovenAppPreview")
        controller.addScriptMessageHandler(self, contentWorld: .page, name: "wovenAppData")
        controller.addUserScript(WKUserScript(source: Self.observer, injectionTime: .atDocumentStart, forMainFrameOnly: true))
        controller.addUserScript(WKUserScript(source: Self.silence, injectionTime: .atDocumentStart, forMainFrameOnly: false))
        let view = WKWebView(frame: NSRect(x: 0, y: 0, width: width, height: height), configuration: configuration)
        view.appearance = NSAppearance(named: appearance == "dark" ? .darkAqua : .aqua)
        view.navigationDelegate = self
        view.uiDelegate = self
        webView = view
        let window = NSWindow(contentRect: NSRect(x: -20_000, y: -20_000, width: width, height: height),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.alphaValue = 0
        window.ignoresMouseEvents = true
        window.isExcludedFromWindowsMenu = true
        window.collectionBehavior = [.transient, .ignoresCycle]
        window.contentView = view
        window.orderFrontRegardless()
        // A page that never yields (a loop with no end) would hold every call
        // into it; ending its process ends them.
        let watchdog = Task { [weak self, weak view] in
            try? await Task.sleep(for: Self.runLimit)
            guard !Task.isCancelled, let self, let view else { return }
            self.stuck = true
            self.loaded(false)
            let end = NSSelectorFromString("_killWebContentProcessAndResetState")
            if view.responds(to: end) { view.perform(end) }
        }
        defer {
            watchdog.cancel()
            view.stopLoading()
            view.navigationDelegate = nil
            view.uiDelegate = nil
            controller.removeAllScriptMessageHandlers()
            controller.removeAllUserScripts()
            window.contentView = nil
            window.orderOut(nil)
        }

        let bootstrap = HTMLArtifactView.Coordinator.Configuration(
            token: token, state: DesktopArtifactStateSnapshot(state), editable: true)
        let configurationJSON = (try? String(decoding: JSONEncoder().encode(bootstrap), as: UTF8.self)) ?? "{}"
        let rendered = HTMLArtifactDocument.render(html: html, artifactConfigurationJSON: configurationJSON)
        let timer = Task { [weak self] in
            try? await Task.sleep(for: Self.loadLimit)
            self?.loaded(false)
        }
        let finished = await withCheckedContinuation { continuation in
            waiter = continuation
            view.loadHTMLString(rendered, baseURL: nil)
        }
        timer.cancel()
        // As the library does once the page loads.
        _ = try? await view.callAsyncJavaScript(
            "window.__wovenArtifactUpdate?.(token, JSON.parse(state))",
            arguments: ["token": token, "state": DesktopArtifactStateSnapshot(document.artifactStateSnapshot).json],
            in: nil, contentWorld: .page)
        try? await Task.sleep(for: .milliseconds(300))

        var metadata: [String: JSONValue] = ["width": .integer(Int64(width)), "height": .integer(Int64(height))]
        if !finished { metadata["loaded"] = .bool(false) }
        if !script.isEmpty {
            do {
                let value = try await view.callAsyncJavaScript("""
                    const run = async () => { \(script)
                    };
                    const result = await Promise.race([run(), new Promise((_, reject) => setTimeout(
                      () => reject(new Error('The script did not finish within \(Self.scriptLimit) seconds.')), \(Self.scriptLimit * 1_000)))]);
                    const json = JSON.stringify(result);
                    return json === undefined ? null : JSON.parse(json);
                    """, arguments: [:], in: nil, contentWorld: .page)
                if let value, !(value is NSNull), JSONSerialization.isValidJSONObject([value]),
                   let data = try? JSONSerialization.data(withJSONObject: [value]),
                   case .array(let values)? = try? JSONDecoder().decode(JSONValue.self, from: data), let first = values.first {
                    metadata["scriptResult"] = first
                }
            } catch {
                metadata["scriptError"] = .string(Self.scriptMessage(error))
            }
            _ = try? await view.callAsyncJavaScript(
                "await Promise.race([window.wovenArtifact?.flush().catch(() => {}), new Promise(done => setTimeout(done, 2000))])",
                arguments: [:], in: nil, contentWorld: .page)
            try? await Task.sleep(for: .milliseconds(300))
        }

        let configurationRect = WKSnapshotConfiguration()
        configurationRect.rect = view.bounds
        configurationRect.snapshotWidth = NSNumber(value: width)
        guard !stuck, let image = try? await view.takeSnapshot(configuration: configurationRect) else {
            return .error(stuck
                ? "The app did not answer within \(Self.runLimit.components.seconds) seconds: something in it runs without ever yielding, such as a loop with no end."
                : "The app could not be captured.")
        }
        metadata["consoleMessages"] = .array(consoleMessages.map { .object($0.mapValues(JSONValue.string)) })
        metadata["state"] = .object(document.artifactStateSnapshot.values)
        let reserve = (try? JSONEncoder().encode(JSONValue.object(metadata)).count) ?? 0
        guard reserve < WovenAutomationHost.maximumResultBytes / 2 else {
            return .error("What the app saved and logged is too large to return with its image.")
        }
        let budget = (WovenAutomationHost.maximumResultBytes - reserve - 16_384) / 4 * 3
        let background: NSColor = appearance == "dark" ? .black : .white
        guard let png = VisualReplyPreview.png(image, width: width, height: height, background: background, limit: budget) else {
            return .error("The preview image does not fit in a tool result.")
        }
        metadata["screenshotWidth"] = .integer(Int64(png.width))
        metadata["screenshotHeight"] = .integer(Int64(png.height))
        let text = (try? JSONEncoder().encode(JSONValue.object(metadata))).map { String(decoding: $0, as: UTF8.self) } ?? "{}"
        return ToolResult(content: [.text(text), .image(data: png.data.base64EncodedString(), mimeType: "image/png")])
    }

    private static func scriptMessage(_ error: any Error) -> String {
        let info = (error as NSError).userInfo
        let message = info["WKJavaScriptExceptionMessage"] as? String ?? error.localizedDescription
        return String(message.prefix(2_000))
    }

    private func loaded(_ ready: Bool) {
        let waiting = waiter
        waiter = nil
        waiting?.resume(returning: ready)
    }

    private func log(_ level: String, _ text: String) {
        guard consoleMessages.count < 100 else { return }
        let value = String(text.prefix(2_000))
        guard consoleBytes + value.utf8.count <= 32_768 else { return }
        consoleBytes += value.utf8.count
        consoleMessages.append(["level": level, "text": value])
    }

    // MARK: The page

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard message.webView === webView, message.frameInfo.isMainFrame, let body = message.body as? [String: Any] else { return }
        if message.name == "wovenAppPreview" {
            let level = body["level"] as? String ?? "log"
            log(["log", "info", "warn", "error", "debug"].contains(level) ? level : "log", body["text"] as? String ?? "")
            return
        }
        guard message.name == "wovenArtifactState", let requestID = body["requestID"] as? String else { return }
        var error: String?
        do {
            let request = try ArtifactStateMessage.decode(body, token: token)
            var edit = request.edit
            // As in the library, an edit sent before the one before it
            // landed expects the version that one left.
            if let prior = landed[edit.key], prior.requestID == request.previousRequestID,
               prior.version > (edit.expectedVersion ?? 0) {
                edit.expectedVersion = prior.version
            }
            try document.applyArtifactStateEdits([edit], at: Date().formatted(.iso8601))
            landed[edit.key] = (request.requestID, document.artifactState?[edit.key]?.version ?? 0)
        } catch let failure {
            error = failure.localizedDescription
        }
        let snapshot = DesktopArtifactStateSnapshot(document.artifactStateSnapshot)
        let payload = "{\"state\":\(snapshot.json),\"error\":\(error.flatMap { try? String(decoding: JSONEncoder().encode($0), as: UTF8.self) } ?? "null")}"
        Task { [weak self] in
            guard let self, let webView = self.webView else { return }
            _ = try? await webView.callAsyncJavaScript(
                "window.__wovenArtifactStateReply?.(token, requestID, JSON.parse(payload))",
                arguments: ["token": self.token, "requestID": requestID, "payload": payload], in: nil, contentWorld: .page)
        }
    }

    /// A preview runs no script of the person's: one could change their data.
    func userContentController(_ userContentController: WKUserContentController,
                               didReceive message: WKScriptMessage) async -> (Any?, String?) {
        (["error": "An app's data is not loaded in a preview."], nil)
    }

    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction) async -> WKNavigationActionPolicy {
        switch AppWebRuntime.navigation(navigationAction, current: webView.url) {
        case .allow: return .allow
        case .download:
            log("info", "The app offered a file to save; in the library the person chooses where.")
            return .cancel
        case .cancel:
            if navigationAction.navigationType == .linkActivated, let url = navigationAction.request.url {
                log("warn", "A link was not followed; an app does not leave its page: \(url.absoluteString.prefix(200))")
            }
            return .cancel
        }
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { loaded(true) }
    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: any Error) { loaded(false) }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: any Error) { loaded(false) }
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        log("error", "The app's page stopped.")
        loaded(false)
    }

    // MARK: Dialogs, answered here

    func webView(_ webView: WKWebView, runJavaScriptAlertPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo) async {
        log("info", "alert: \(message)")
    }

    func webView(_ webView: WKWebView, runJavaScriptConfirmPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo) async -> Bool {
        log("info", "confirm, answered OK: \(message)")
        return true
    }

    func webView(_ webView: WKWebView, runJavaScriptTextInputPanelWithPrompt prompt: String, defaultText: String?,
                 initiatedByFrame frame: WKFrameInfo) async -> String? {
        log("info", "prompt, answered with its default: \(prompt)")
        return defaultText ?? ""
    }

    func webView(_ webView: WKWebView, runOpenPanelWith parameters: WKOpenPanelParameters,
                 initiatedByFrame frame: WKFrameInfo) async -> [URL]? {
        log("info", "The app asked for a file; in the library the person picks one.")
        return nil
    }

    func webView(_ webView: WKWebView, decideMediaCapturePermissionsFor origin: WKSecurityOrigin,
                 initiatedBy frame: WKFrameInfo, type: WKMediaCaptureType) async -> WKPermissionDecision { .deny }
}
