import SwiftUI
import WebKit
import WovenProtocol

/// An App's live document in its sandboxed web view, configured the same on
/// a Mac, an iPhone and an iPad.
@MainActor struct HTMLArtifactView {
    @Environment(\.wovenTheme) private var theme
    let html: String
    /// The data the App is linked to; nil when it is linked to none.
    var data: AppDataAccess?
    var onDataStatus: ((AppDataStatus) -> Void)?
    var persistentState: [String: ArtifactStateEntry] = [:]
    var readState: (() -> [String: ArtifactStateEntry])?
    var saveState: ((ArtifactStateEdit, Task<ArtifactStateWriteResult, any Error>?) -> Task<ArtifactStateWriteResult, any Error>)?
    var onSaveError: ((String?) -> Void)?
    /// Reports whether this document generation holds input that failed to save,
    /// so quitting cannot report success while it is unsaved.
    var reportUnsaved: ((_ generation: String, _ unsaved: Bool) -> Void)?
    var retrySignal = 0

    func makeCoordinator() -> Coordinator { Coordinator(parent: self) }

    fileprivate func makeWebView(_ coordinator: Coordinator) -> WKWebView {
        let configuration = AppWebRuntime.configuration()
        configuration.userContentController.add(coordinator, name: "wovenArtifactState")
        configuration.userContentController.addScriptMessageHandler(coordinator, contentWorld: .page, name: "wovenAppData")
        let webView = WKWebView(frame: .zero, configuration: configuration)
        webView.navigationDelegate = coordinator
        webView.uiDelegate = coordinator.panels
        coordinator.webView = webView
        return webView
    }

    fileprivate func update(_ webView: WKWebView, _ coordinator: Coordinator) {
        coordinator.parent = self
        let emptyDarkBackground = html.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && theme.colorScheme == .dark
            ? theme.palette.workspaceHex : nil
        // A transient lifecycle pause must not reload the document: accepted
        // input and its retry state still belong to this WebView generation.
        // The model closes write admission while editing is suspended.
        let editable = saveState != nil
        if coordinator.html != html || coordinator.dataLink != data?.link || coordinator.emptyDarkBackground != emptyDarkBackground || coordinator.editable != editable {
            coordinator.html = html
            coordinator.dataLink = data?.link
            coordinator.watched.removeAll()
            coordinator.dataStatus = AppDataStatus()
            coordinator.emptyDarkBackground = emptyDarkBackground
            coordinator.editable = editable
            // The replaced document discards its unsaved input along with its WebView state.
            if !coordinator.saveErrors.isEmpty { reportUnsaved?(coordinator.token, false) }
            coordinator.token = UUID().uuidString
            coordinator.panels.reset()
            coordinator.latestWrites.removeAll()
            coordinator.saveErrors.removeAll()
            coordinator.lastState = DesktopArtifactStateSnapshot(persistentState)
            let config = Coordinator.Configuration(token: coordinator.token, state: coordinator.lastState!, editable: editable)
            let json = (try? String(decoding: JSONEncoder().encode(config), as: UTF8.self)) ?? "{}"
            let rendered = HTMLArtifactDocument.render(html: html, emptyDarkBackground: emptyDarkBackground,
                artifactConfigurationJSON: json)
            webView.loadHTMLString(rendered, baseURL: nil)
        } else {
            coordinator.pushLatestState()
        }
        if coordinator.retrySignal != retrySignal {
            coordinator.retrySignal = retrySignal
            Task { _ = try? await webView.callAsyncJavaScript("await window.__wovenArtifactRetry?.()", arguments: [:], in: nil, contentWorld: .page) }
        }
    }

    fileprivate static func dismantle(_ webView: WKWebView, _ coordinator: Coordinator) {
        webView.configuration.userContentController.removeScriptMessageHandler(forName: "wovenArtifactState")
        webView.configuration.userContentController.removeScriptMessageHandler(forName: "wovenAppData", contentWorld: .page)
        webView.navigationDelegate = nil
        webView.uiDelegate = nil
        coordinator.webView = nil
        if !coordinator.saveErrors.isEmpty { coordinator.parent.reportUnsaved?(coordinator.token, false) }
    }

    @MainActor final class Coordinator: NSObject, WKNavigationDelegate, WKScriptMessageHandler, WKScriptMessageHandlerWithReply {
        struct Configuration: Encodable {
            let token: String
            let state: DesktopArtifactStateSnapshot
            let editable: Bool
        }
        var parent: HTMLArtifactView
        weak var webView: WKWebView?
        var html: String?
        var dataLink: AppDataLink?
        /// The requests the App keeps showing, so an answer that comes after it stopped leaves no status.
        var watched: Set<String> = []
        var dataStatus = AppDataStatus() {
            didSet { if dataStatus != oldValue { reportDataStatus() } }
        }
        var lastState: DesktopArtifactStateSnapshot?
        var emptyDarkBackground: UInt32?
        var editable = false
        var token = ""
        var retrySignal = 0
        var latestWrites: [String: (id: String, write: Task<ArtifactStateWriteResult, any Error>)] = [:]
        var saveErrors: [String: String] = [:]
        let panels = AppPagePanels()
        init(parent: HTMLArtifactView) { self.parent = parent }

        func updateSaveError(_ message: String?, key: String, generation: String) {
            guard generation == token else { return }
            saveErrors[key] = message
            parent.onSaveError?(saveErrors.sorted { $0.key < $1.key }.first?.value)
            parent.reportUnsaved?(generation, !saveErrors.isEmpty)
        }

        func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
            guard message.name == "wovenArtifactState", message.frameInfo.isMainFrame,
                  message.webView === webView, editable, let save = parent.saveState,
                  let body = message.body as? [String: Any], body["token"] as? String == token,
                  let requestID = body["requestID"] as? String, !requestID.isEmpty, requestID.utf8.count <= 64 else { return }
            let request: ArtifactStateMessage
            do { request = try ArtifactStateMessage.decode(body, token: token) }
            catch {
                let key = (body["edit"] as? [String: Any])?["key"] as? String ?? "invalid-request"
                updateSaveError(ArtifactInputError.invalidMessage.localizedDescription, key: key, generation: token)
                let activeToken = token
                Task { await reply(token: activeToken, requestID: requestID, state: currentSnapshot,
                    error: ArtifactInputError.invalidMessage.localizedDescription) }
                return
            }
            let previous: Task<ArtifactStateWriteResult, any Error>?
            if let priorID = request.previousRequestID {
                guard let prior = latestWrites[request.edit.key], prior.id == priorID else {
                    updateSaveError(ArtifactInputError.invalidMessage.localizedDescription, key: request.edit.key, generation: request.token)
                    Task { await reply(token: request.token, requestID: request.requestID, state: currentSnapshot,
                        error: ArtifactInputError.invalidMessage.localizedDescription) }
                    return
                }
                previous = prior.write
            } else { previous = nil }
            // Admission is synchronous, so closing this view cannot detach a
            // write from the application's existing shutdown flush barrier.
            let write = save(request.edit, previous)
            latestWrites[request.edit.key] = (request.requestID, write)
            Task { @MainActor [weak self] in
                guard let self else { return }
                do {
                    let result = try await write.value
                    self.updateSaveError(nil, key: request.edit.key, generation: request.token)
                    await self.reply(token: request.token, requestID: request.requestID, state: result.snapshot, error: nil)
                } catch {
                    self.updateSaveError(error.localizedDescription, key: request.edit.key, generation: request.token)
                    await self.reply(token: request.token, requestID: request.requestID, state: (error as? ArtifactInputFailure)?.snapshot ?? self.currentSnapshot,
                                     error: error.localizedDescription)
                }
            }
        }

        /// Told after the current view update, which may be what reset it.
        private func reportDataStatus() {
            let status = dataStatus
            Task { [weak self] in
                guard let self, self.dataStatus == status else { return }
                self.parent.onDataStatus?(status)
            }
        }

        /// One request of the App's to the script it is linked to.
        func userContentController(_ userContentController: WKUserContentController,
                                   didReceive message: WKScriptMessage) async -> (Any?, String?) {
            guard message.name == "wovenAppData", message.frameInfo.isMainFrame, message.webView === webView,
                  let body = message.body as? [String: Any], body["token"] as? String == token,
                  let action = body["action"] as? String, let request = body["request"] as? String else {
                return (["error": "This App can't be reached."], nil)
            }
            guard let data = parent.data else { return (["error": "This App isn't linked to any data."], nil) }
            if action == "stop" {
                watched.remove(request)
                dataStatus.views[request] = nil
                return ([String: Any](), nil)
            }
            let generation = token, watching = action == "watch"
            if watching { watched.insert(request) }
            func show(_ view: AppDataStatus.View) {
                if watching, generation == token, watched.contains(request) { dataStatus.views[request] = view }
            }
            do {
                let answer = try await data.ask(request, watching, body["known"] as? String)
                var reply: [String: Any] = ["digest": answer.digest, "at": answer.at.timeIntervalSince1970 * 1000]
                if let text = answer.answer { reply["answer"] = text }
                switch answer.kept {
                case nil: show(.live)
                case .opening: show(.opening(answer.at))
                case .unreachable:
                    show(.unreachable(answer.at))
                    reply["error"] = "\(data.machine) is offline."
                }
                if let kept = answer.kept { reply["kept"] = kept.rawValue }
                return (reply, nil)
            } catch {
                let message = serverMessage(error)
                show(.failed(message))
                return (["error": message], nil)
            }
        }

        private var currentSnapshot: ArtifactStateSnapshot {
            let state = parent.readState?() ?? parent.persistentState
            return .init(values: state.compactMapValues(\.value), versions: state.mapValues(\.version))
        }

        private func reply(token requestToken: String, requestID: String, state: ArtifactStateSnapshot, error: String?) async {
            guard requestToken == token, let webView else { return }
            let snapshot = DesktopArtifactStateSnapshot(state)
            let payload: JSONValue = .object([
                "state": (try? JSONDecoder().decode(JSONValue.self, from: Data(snapshot.json.utf8))) ?? .object([:]),
                "error": error.map(JSONValue.string) ?? .null
            ])
            guard let data = try? JSONEncoder().encode(payload) else { return }
            _ = try? await webView.callAsyncJavaScript(
                "window.__wovenArtifactStateReply?.(token, requestID, JSON.parse(payload))",
                arguments: ["token": token, "requestID": requestID, "payload": String(decoding: data, as: UTF8.self)],
                in: nil, contentWorld: .page)
        }

        func pushLatestState(force: Bool = false) {
            let snapshot = DesktopArtifactStateSnapshot(parent.persistentState)
            guard force || snapshot != lastState else { return }
            lastState = snapshot
            guard let webView else { return }
            let token = token, state = snapshot.json
            Task {
                _ = try? await webView.callAsyncJavaScript(
                    "window.__wovenArtifactUpdate?.(token, JSON.parse(state))",
                    arguments: ["token": token, "state": state], in: nil, contentWorld: .page)
            }
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { pushLatestState(force: true) }

        func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction) async -> WKNavigationActionPolicy {
            switch AppWebRuntime.navigation(navigationAction, current: webView.url) {
            case .allow: .allow
            case .download: .download
            case .cancel: .cancel
            }
        }

        func webView(_ webView: WKWebView, navigationAction: WKNavigationAction, didBecome download: WKDownload) {
            download.delegate = panels
        }
    }
}

#if os(macOS)
extension HTMLArtifactView: NSViewRepresentable {
    func makeNSView(context: Context) -> WKWebView { makeWebView(context.coordinator) }
    func updateNSView(_ webView: WKWebView, context: Context) { update(webView, context.coordinator) }
    static func dismantleNSView(_ webView: WKWebView, coordinator: Coordinator) { dismantle(webView, coordinator) }
}
#else
extension HTMLArtifactView: UIViewRepresentable {
    func makeUIView(context: Context) -> WKWebView {
        let webView = makeWebView(context.coordinator)
        webView.scrollView.showsVerticalScrollIndicator = false
        webView.scrollView.showsHorizontalScrollIndicator = false
        return webView
    }
    func updateUIView(_ webView: WKWebView, context: Context) { update(webView, context.coordinator) }
    static func dismantleUIView(_ webView: WKWebView, coordinator: Coordinator) { dismantle(webView, coordinator) }
}
#endif
