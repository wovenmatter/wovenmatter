import Foundation
import WebKit

/// Theme only the app-owned empty state, never authored HTML or linked data.
enum HTMLArtifactDocument {
    /// What an App may load: only what it carries itself. Scripts, styles,
    /// images, media, fonts, workers and WebAssembly come inline or as `data:`
    /// and `blob:` URLs, and nothing reaches the network. `eval` and
    /// WebAssembly give a page no way out that its inline scripts lack.
    static let contentSecurityPolicy = "default-src 'none'; script-src 'unsafe-inline' 'unsafe-eval' 'wasm-unsafe-eval' data: blob:; "
        + "style-src 'unsafe-inline' data: blob:; img-src data: blob:; media-src data: blob:; font-src data: blob:; "
        + "worker-src data: blob:; connect-src data: blob:; form-action 'none'; base-uri 'none'"

    static func render(html: String, linkedDataJSON: String?, emptyDarkBackground: UInt32? = nil,
                       artifactConfigurationJSON: String? = nil) -> String {
        let isEmpty = html.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let emptyStyle = (isEmpty ? emptyDarkBackground : nil).map { background in
            String(format: "body { background: #%06X; } .woven-empty { color: #%06X; } .woven-empty h2 { color: #%06X; }",
                   background, WovenColors.darkMutedForeground, WovenColors.darkForeground)
        } ?? ""
        let body = isEmpty
            ? """
              <main class="woven-empty">
                <h2>App</h2>
                <p>Ask an agent to build this App, such as a dashboard, calculator, or visual on live data.</p>
              </main>
              """
            : html
        let data = scriptJSON(linkedDataJSON ?? "null")
        let stateScript = artifactConfigurationJSON.map {
            "<script>window.__wovenArtifactConfiguration = \(scriptJSON($0));\n\(ArtifactStateScript.bootstrap)</script>"
        } ?? ""
        return """
        <!doctype html>
        <html>
        <head>
          <meta charset="utf-8">
          <meta name="viewport" content="width=device-width, initial-scale=1">
          <meta http-equiv="Content-Security-Policy" content="\(contentSecurityPolicy)">
          <style>
            :root { color-scheme: light dark; font-family: -apple-system, BlinkMacSystemFont, sans-serif; }
            html, body { min-height: 100%; margin: 0; }
            body { padding: 24px; box-sizing: border-box; }
            .woven-empty { min-height: calc(100vh - 48px); display: grid; place-content: center; text-align: center; color: #64706b; }
            .woven-empty h2 { margin: 0 0 6px; color: #15382d; font-size: 18px; }
            .woven-empty p { margin: 0; font-size: 13px; }
            \(emptyStyle)
          </style>
          <script>window.wovenMatterData = \(data);</script>
          \(stateScript)
        </head>
        <body>\(body)</body>
        </html>
        """
    }

    private static func scriptJSON(_ json: String) -> String {
        json
            .replacingOccurrences(of: "&", with: "\\u0026")
            .replacingOccurrences(of: "<", with: "\\u003c")
            .replacingOccurrences(of: ">", with: "\\u003e")
            .replacingOccurrences(of: "\u{2028}", with: "\\u2028")
            .replacingOccurrences(of: "\u{2029}", with: "\\u2029")
    }
}

/// The web view configuration every App runs in, in its pane and in an
/// agent's preview alike: nothing stored, no windows of its own, and no WebRTC,
/// which reaches the network outside the content security policy.
@MainActor enum AppWebRuntime {
    static func configuration() -> WKWebViewConfiguration {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.defaultWebpagePreferences.allowsContentJavaScript = true
        configuration.preferences.javaScriptCanOpenWindowsAutomatically = false
        #if os(iOS)
        configuration.allowsInlineMediaPlayback = true
        #endif
        #if os(macOS)
        disablePeerConnections(configuration.preferences)
        #endif
        configuration.userContentController.addUserScript(WKUserScript(
            source: withoutPeerConnections, injectionTime: .atDocumentStart, forMainFrameOnly: false))
        return configuration
    }

    #if os(macOS)
    /// Whether this WebKit has the switch that turns WebRTC off in every frame.
    static var canDisablePeerConnections: Bool {
        WKPreferences().responds(to: NSSelectorFromString("_setPeerConnectionEnabled:"))
    }

    /// WebKit's own switch, when this WebKit has it, turns WebRTC off in every
    /// frame. It is the Mac's; elsewhere only the script below removes WebRTC.
    private static func disablePeerConnections(_ preferences: WKPreferences) {
        let selector = NSSelectorFromString("_setPeerConnectionEnabled:")
        guard preferences.responds(to: selector), let method = class_getInstanceMethod(type(of: preferences), selector) else { return }
        typealias Setter = @convention(c) (AnyObject, Selector, Bool) -> Void
        unsafeBitCast(method_getImplementation(method), to: Setter.self)(preferences, selector, false)
    }
    #endif

    /// Removes WebRTC from each document as it starts, should WebKit lack the switch.
    static let withoutPeerConnections = """
    for (const name of ['RTCPeerConnection', 'webkitRTCPeerConnection', 'RTCDataChannel', 'RTCRtpSender', 'RTCRtpReceiver',
      'RTCRtpTransceiver', 'RTCIceTransport', 'RTCDtlsTransport', 'RTCSctpTransport']) { try { delete window[name]; } catch (_) {} }
    """

    enum Navigation { case allow, download, cancel }

    /// An App's document stays the one it was given. It may move to one of its
    /// own fragments, and hand the person a file it made (`blob:` or `data:`) to
    /// save where they choose. Nothing else navigates.
    static func navigation(_ action: WKNavigationAction, current: URL?) -> Navigation {
        guard let url = action.request.url, let scheme = url.scheme?.lowercased() else { return .cancel }
        if action.shouldPerformDownload, ["blob", "data"].contains(scheme) { return .download }
        guard scheme == "about" else { return .cancel }
        if action.navigationType == .other { return .allow }
        // WebKit's about: URLs report no fragment of their own, so compare the text.
        let target = url.absoluteString.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false)
        let page = current?.absoluteString.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false).first
        return target.count == 2 && target.first == page ? .allow : .cancel
    }
}
