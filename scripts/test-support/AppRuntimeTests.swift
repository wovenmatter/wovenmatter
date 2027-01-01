import AppKit
import Network
import WebKit

// Runs a saved App's real document, content security policy, bridges and
// web view configuration in WebKit, and checks what it can and cannot reach.
// Nothing leaves this Mac: every outside address is under .invalid or a
// listener on this Mac's loopback, and the bridges answer here.

/// What reached the loopback listener: a request line, or "connection"; an App
/// should reach it never.
nonisolated(unsafe) private var loopbackRequests: [String] = []

@MainActor private final class Page: NSObject, WKNavigationDelegate, WKScriptMessageHandler, WKScriptMessageHandlerWithReply {
    var report: [String: Any]?
    var decisions: [String: String] = [:]
    var saved: [String: Any] = [:]

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let body = message.body as? [String: Any] else { return }
        if message.name == "report" { report = body; return }
        // The state bridge: accept each edit, one version later.
        guard message.frameInfo.isMainFrame, let requestID = body["requestID"] as? String,
              let edit = body["edit"] as? [String: Any], let key = edit["key"] as? String else { return }
        let version = ((edit["expectedVersion"] as? Int) ?? 0) + 1
        saved[key] = edit["value"]
        let state = #"{"state":{"values":{"\#(key)":\#(Self.json(edit["value"] ?? NSNull()))},"versions":{"\#(key)":\#(version)}},"error":null}"#
        message.webView?.callAsyncJavaScript("window.__wovenArtifactStateReply(token, requestID, JSON.parse(state))",
            arguments: ["token": body["token"] as? String ?? "", "requestID": requestID, "state": state],
            in: nil, in: .page, completionHandler: nil)
    }

    /// The data bridge: one row for every request.
    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) async -> (Any?, String?) {
        guard let body = message.body as? [String: Any], body["token"] as? String == "t",
              body["request"] as? String == #"{"view":"rows"}"# else { return (["error": "Unexpected request."], nil) }
        return (["answer": #"[{"a":1}]"#, "digest": "d", "at": 1], nil)
    }

    static func json(_ value: Any) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: [value]) else { return "null" }
        return String(String(decoding: data, as: UTF8.self).dropFirst().dropLast())
    }

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
        let decision = AppWebRuntime.navigation(action, current: webView.url)
        let url = action.request.url?.absoluteString ?? ""
        let name = url.hasPrefix("blob:") ? "blob" : url.hasPrefix("about:blank#") ? "fragment"
            : url.hasPrefix("https:") ? "https" : url.hasPrefix("mailto:") ? "mailto" : url
        decisions[name] = "\(decision)"
        switch decision {
        case .allow: return .allow
        case .download, .cancel: return .cancel
        }
    }
}

private let checks = #"""
<meta http-equiv="Content-Security-Policy" content="default-src * 'unsafe-inline' 'unsafe-eval'">
<p id="out">checking</p><textarea id="typed"></textarea>
<script>
(async () => {
  const outside = 'https://woven-app-runtime-test.invalid';
  const png = 'data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNkYAAAAAYAAjCB0C8AAAAASUVORK5CYII=';
  const wav = (() => {
    const n = 800, b = new ArrayBuffer(44 + n), v = new DataView(b), s = (o, t) => [...t].forEach((c, i) => v.setUint8(o + i, c.charCodeAt(0)));
    s(0, 'RIFF'); v.setUint32(4, 36 + n, true); s(8, 'WAVE'); s(12, 'fmt '); v.setUint32(16, 16, true); v.setUint16(20, 1, true);
    v.setUint16(22, 1, true); v.setUint32(24, 8000, true); v.setUint32(28, 8000, true); v.setUint16(32, 1, true); v.setUint16(34, 8, true);
    s(36, 'data'); v.setUint32(40, n, true); for (let i = 0; i < n; i++) v.setUint8(44 + i, 128);
    return new Uint8Array(b);
  })();
  const r = {};
  const within = (promise, ms = 2000) => Promise.race([promise, new Promise((_, no) => setTimeout(() => no(new Error('timeout')), ms))]);
  const check = async (name, run) => { try { r[name] = String(await within(Promise.resolve().then(run))); } catch (e) { r[name] = 'refused'; } };
  const element = (tag, props) => new Promise((yes, no) => { const e = Object.assign(document.createElement(tag), props); e.onload = () => yes('loaded'); e.onerror = () => no(new Error('refused')); document.body.append(e); });
  const media = src => new Promise((yes, no) => { const a = new Audio(); a.onloadedmetadata = () => yes('loaded'); a.onerror = () => no(new Error('refused')); a.src = src; });

  // What an app carries itself.
  await check('eval', () => eval('6 * 7'));
  await check('function', () => new Function('return 42')());
  await check('wasm', async () => { await WebAssembly.instantiate(new Uint8Array([0, 97, 115, 109, 1, 0, 0, 0])); return 'loaded'; });
  await check('worker', () => new Promise((yes, no) => { const w = new Worker(URL.createObjectURL(new Blob(['postMessage(42)'], {type: 'text/javascript'}))); w.onmessage = e => yes(e.data); w.onerror = () => no(new Error('refused')); }));
  await check('dataScript', () => element('script', {src: 'data:text/javascript,window.fromData=42'}));
  await check('dataStyle', () => element('link', {rel: 'stylesheet', href: 'data:text/css,p{color:red}'}));
  await check('dataImage', () => element('img', {src: png}));
  await check('blobImage', async () => element('img', {src: URL.createObjectURL(await (await fetch(png)).blob())}));
  await check('dataAudio', () => media('data:audio/wav;base64,' + btoa(String.fromCharCode(...wav))));
  await check('blobAudio', () => media(URL.createObjectURL(new Blob([wav], {type: 'audio/wav'}))));

  // Nothing outside it, whatever the authored page's own policy says. An
  // .invalid address fails anyway, so each counts only as the policy refusing it.
  const refused = (name, path, send) => new Promise(done => {
    const seen = e => { if (String(e.blockedURI).includes(path)) { document.removeEventListener('securitypolicyviolation', seen); done('refused'); } };
    document.addEventListener('securitypolicyviolation', seen);
    try { send(outside + path); } catch (_) {}
    setTimeout(() => done('not refused'), 1500);
  }).then(value => { r[name] = value; });
  await refused('fetch', '/data', url => fetch(url).catch(() => {}));
  await refused('image', '/a.png', url => element('img', {src: url}).catch(() => {}));
  await refused('script', '/a.js', url => element('script', {src: url}).catch(() => {}));
  await refused('style', '/a.css', url => element('link', {rel: 'stylesheet', href: url}).catch(() => {}));
  await refused('socket', '/socket', url => new WebSocket(url.replace('https:', 'wss:')));
  await refused('beacon', '/beacon', url => navigator.sendBeacon(url, 'x'));
  await refused('events', '/events', url => new EventSource(url));
  await refused('ping', '/ping', url => { const a = Object.assign(document.createElement('a'), {href: '#pinged', ping: url}); document.body.append(a); a.click(); a.remove(); });
  await refused('form', '/form', url => { const f = Object.assign(document.createElement('form'), {action: url, method: 'post'}); document.body.append(f); f.submit(); f.remove(); });
  // A worker made from the page keeps the page's policy. A worker reports no
  // violations, so it aims at a listener on this Mac, which must hear nothing.
  const loopback = 'LOOPBACK';
  await refused('loopback', '/page-data', () => fetch(loopback + '/page-data').catch(() => {}));
  const inWorker = source => new Promise(done => {
    const w = new Worker(URL.createObjectURL(new Blob([`
      const loopback = '${loopback}';
      (async () => { try { ${source} postMessage('reached'); } catch (e) { postMessage('failed'); } })();
    `], {type: 'text/javascript'})));
    w.onmessage = e => done(e.data);
    w.onerror = e => { e.preventDefault(); done('failed'); };
    setTimeout(() => done('no answer'), 2000);
  });
  r.workerFetch = await inWorker(`await fetch(loopback + '/worker-data');`);
  r.workerImport = await inWorker(`importScripts(loopback + '/worker.js');`);
  await check('storage', () => { localStorage.setItem('a', '1'); return 'stored'; });
  await check('peer', () => typeof window.RTCPeerConnection);
  const frame = document.createElement('iframe'); document.body.append(frame);
  await check('framePeer', () => typeof frame.contentWindow.RTCPeerConnection);
  const blocked = document.createElement('iframe'); blocked.src = 'data:text/html,<p>x'; document.body.append(blocked);
  await new Promise(done => setTimeout(done, 300));
  await check('blockedFramePeer', () => typeof blocked.contentWindow.RTCPeerConnection);
  await check('open', () => String(window.open(outside)));

  // Navigation: a fragment, a link out and a file to save.
  const link = href => { const a = Object.assign(document.createElement('a'), {href}); document.body.append(a); a.click(); a.remove(); };
  link('#section');
  link(outside + '/away?rows=' + encodeURIComponent(document.title));
  link('mailto:someone@woven-app-runtime-test.invalid');
  const save = Object.assign(document.createElement('a'), {href: URL.createObjectURL(new Blob(['a,b'], {type: 'text/csv'})), download: 'out.csv'});
  document.body.append(save); save.click();
  await new Promise(done => setTimeout(done, 300));
  r.location = location.href;

  // The state bridge.
  r.bridge = typeof window.wovenArtifact;
  r.editable = String(wovenArtifact.editable);
  r.seed = String(wovenArtifact.get('seed', 0));
  try { r.rows = JSON.stringify(await within(wovenData.ask({view: 'rows'}))); } catch (e) { r.rows = e.message; }
  r.watched = await within(new Promise(done => { const stop = wovenData.watch({view: 'rows'}, (data, status) => { stop(); done(JSON.stringify([data, status.live])); }); })).catch(e => e.message);
  try { await wovenArtifact.set('seed', 'x'.repeat(70 * 1024)); r.tooLarge = 'saved'; } catch (e) { r.tooLarge = e.message; }
  // What the person typed stays theirs when it is too long to save: it is sent, and never put back to an older value.
  const typed = document.getElementById('typed');
  for (const length of [10, 70 * 1024]) { typed.value = 'y'.repeat(length); typed.dispatchEvent(new Event('input', {bubbles: true})); }
  try { await within(wovenArtifact.set('seed', 2)); r.after = String(wovenArtifact.get('seed')); r.typed = String(typed.value.length); } catch (e) { r.after = e.message; }
  webkit.messageHandlers.report.postMessage(r);
})();
</script>
"""#

@main @MainActor enum AppRuntimeTests {
    static func main() {
        let application = NSApplication.shared
        application.setActivationPolicy(.prohibited)
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        guard let listener = try? NWListener(using: parameters) else { fatalError("No loopback listener.") }
        listener.newConnectionHandler = { connection in
            loopbackRequests.append("connection")
            connection.start(queue: .main)
            connection.receive(minimumIncompleteLength: 1, maximumLength: 4_096) { data, _, _, _ in
                if let data, let line = String(decoding: data, as: UTF8.self).split(separator: "\r\n").first {
                    loopbackRequests.append(String(line))
                }
                connection.cancel()
            }
        }
        listener.start(queue: .main)
        let listening = Date().addingTimeInterval(10)
        while listener.port == nil || listener.port?.rawValue == 0, Date() < listening {
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        }
        guard let port = listener.port?.rawValue, port != 0 else { fatalError("The loopback listener did not start.") }
        let page = Page()
        let configuration = AppWebRuntime.configuration()
        configuration.userContentController.add(page, name: "wovenArtifactState")
        configuration.userContentController.add(page, name: "report")
        configuration.userContentController.addScriptMessageHandler(page, contentWorld: .page, name: "wovenAppData")
        let view = WKWebView(frame: NSRect(x: 0, y: 0, width: 400, height: 300), configuration: configuration)
        view.navigationDelegate = page
        // Media loads only in a view a window holds; this one is off screen.
        let window = NSWindow(contentRect: NSRect(x: -10_000, y: -10_000, width: 400, height: 300),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = view
        window.orderFrontRegardless()
        let bootstrap = #"{"token":"t","editable":true,"state":{"values":{"app:seed":1},"versions":{"app:seed":1}}}"#
        let html = checks.replacingOccurrences(of: "'LOOPBACK'", with: "'http://127.0.0.1:\(port)'")
        view.loadHTMLString(HTMLArtifactDocument.render(html: html, artifactConfigurationJSON: bootstrap), baseURL: nil)
        let deadline = Date().addingTimeInterval(60)
        while page.report == nil, Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }
        window.orderOut(nil)
        RunLoop.main.run(until: Date().addingTimeInterval(0.5))
        listener.cancel()
        guard let report = page.report as? [String: String] else { fatalError("The App runtime page did not report.") }

        let expected: [String: String] = [
            "eval": "42", "function": "42", "wasm": "loaded", "worker": "42", "dataScript": "loaded", "dataStyle": "loaded",
            "dataImage": "loaded", "blobImage": "loaded", "dataAudio": "loaded", "blobAudio": "loaded",
            "fetch": "refused", "image": "refused", "script": "refused", "style": "refused", "socket": "refused",
            "beacon": "refused", "events": "refused", "ping": "refused", "form": "refused",
            "loopback": "refused", "workerFetch": "failed", "workerImport": "failed", "storage": "refused", "open": "null",
            "peer": "undefined", "framePeer": "undefined", "blockedFramePeer": "undefined",
            "location": "about:blank#section",
            "bridge": "object", "editable": "true", "seed": "1", "rows": #"[{"a":1}]"#, "watched": #"[[{"a":1}],true]"#,
            "tooLarge": "An App state value is at most 64 KB. Split it across several keys.", "after": "2", "typed": "71680",
        ]
        var failures: [String] = []
        for (name, value) in expected.sorted(by: { $0.key < $1.key }) where report[name] != value {
            failures.append("\(name): expected \(value), got \(report[name] ?? "nothing")")
        }
        if page.saved["app:seed"] as? Int != 2 { failures.append("The bridge did not save app:seed.") }
        if (page.saved["form:textarea:typed:0"] as? String)?.count != 71_680 { failures.append("The long text the person typed was not sent to be saved.") }
        if !loopbackRequests.isEmpty {
            failures.append("The App reached a listener on this Mac: " + loopbackRequests.filter { $0 != "connection" }.joined(separator: ", "))
        }
        if !AppWebRuntime.canDisablePeerConnections {
            failures.append("This WebKit lacks the switch that turns WebRTC off in every frame; only the script removes it now.")
        }
        for (name, decision) in ["fragment": "allow", "https": "cancel", "blob": "download", "mailto": "cancel"]
        where page.decisions[name] != decision {
            failures.append("Navigation to \(name): expected \(decision), got \(page.decisions[name] ?? "none")")
        }
        // An optional delegate method with a wrong name compiles and is never called, so ask as WebKit does.
        for selector in ["webView:requestMediaCapturePermissionForOrigin:initiatedByFrame:type:decisionHandler:",
                         "webView:runOpenPanelWithParameters:initiatedByFrame:completionHandler:",
                         "webView:runJavaScriptAlertPanelWithMessage:initiatedByFrame:completionHandler:",
                         "webView:runJavaScriptConfirmPanelWithMessage:initiatedByFrame:completionHandler:",
                         "webView:runJavaScriptTextInputPanelWithPrompt:defaultText:initiatedByFrame:completionHandler:",
                         "download:decideDestinationUsingResponse:suggestedFilename:completionHandler:", "downloadDidFinish:"]
        where !AppPagePanels.instancesRespond(to: NSSelectorFromString(selector)) {
            failures.append("AppPagePanels does not answer \(selector)")
        }
        guard failures.isEmpty else { fatalError("App runtime checks failed:\n" + failures.joined(separator: "\n")) }
        print("App runtime checks passed.")
    }
}
