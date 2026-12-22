import SwiftUI
import WebKit
import WovenProtocol

/// An App's live document in its sandboxed web view, configured the same on
/// a Mac, an iPhone and an iPad.
@MainActor struct HTMLArtifactView {
    @Environment(\.wovenTheme) private var theme
    let html: String
    let linkedDataJSON: String?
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
        if coordinator.html != html || coordinator.emptyDarkBackground != emptyDarkBackground || coordinator.editable != editable {
            coordinator.html = html
            coordinator.emptyDarkBackground = emptyDarkBackground
            coordinator.editable = editable
            // The replaced document discards its unsaved input along with its WebView state.
            if !coordinator.saveErrors.isEmpty { reportUnsaved?(coordinator.token, false) }
            coordinator.token = UUID().uuidString
            coordinator.panels.reset()
            coordinator.latestWrites.removeAll()
            coordinator.saveErrors.removeAll()
            coordinator.lastState = DesktopArtifactStateSnapshot(persistentState)
            coordinator.linkedDataJSON = linkedDataJSON
            let config = Coordinator.Configuration(token: coordinator.token, state: coordinator.lastState!, editable: editable)
            let json = (try? String(decoding: JSONEncoder().encode(config), as: UTF8.self)) ?? "{}"
            let rendered = HTMLArtifactDocument.render(html: html, linkedDataJSON: linkedDataJSON,
                emptyDarkBackground: emptyDarkBackground, artifactConfigurationJSON: json)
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
        webView.navigationDelegate = nil
        webView.uiDelegate = nil
        coordinator.webView = nil
        if !coordinator.saveErrors.isEmpty { coordinator.parent.reportUnsaved?(coordinator.token, false) }
    }

    @MainActor final class Coordinator: NSObject, WKNavigationDelegate, WKScriptMessageHandler {
        struct Configuration: Encodable {
            let token: String
            let state: DesktopArtifactStateSnapshot
            let editable: Bool
        }
        var parent: HTMLArtifactView
        weak var webView: WKWebView?
        var html: String?
        var linkedDataJSON: String?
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
            // Deliver the initial data event once after the authored document
            // loads. Later saved-input echoes must not redraw its interface.
            let dataChanged = force || parent.linkedDataJSON != linkedDataJSON
            guard force || snapshot != lastState || dataChanged else { return }
            lastState = snapshot
            linkedDataJSON = parent.linkedDataJSON
            guard let webView else { return }
            let token = token, data = parent.linkedDataJSON ?? "null", state = snapshot.json
            Task {
                _ = try? await webView.callAsyncJavaScript(
                    "window.__wovenArtifactUpdate?.(token, JSON.parse(state), dataChanged ? JSON.parse(data) : null, dataChanged)",
                    arguments: ["token": token, "state": state, "data": data, "dataChanged": dataChanged], in: nil, contentWorld: .page)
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

// The database link editor is the Mac's; it uses the Mac's database views.
#if os(macOS)
struct DatabaseLinkControl: View {
    @Environment(\.wovenTheme) private var theme
    @Binding var document: NoteDocument
    let snapshot: DatabasesSnapshot
    @State private var showsPopover = false

    private var links: [DatabaseArtifactLink] {
        var result = document.databaseLink.map { [$0] } ?? []
        for block in document.blocks {
            switch block {
            case .table(let table):
                if let link = table.databaseLink { result.append(link) }
            case .richText(let text):
                result.append(contentsOf: text.runs.compactMap(\.databaseLink))
            }
        }
        return result
    }

    var body: some View {
        Button {
            showsPopover.toggle()
        } label: {
            LucideIcon(glyph: .database, size: 14)
                .frame(width: 32, height: 32)
        }
        .buttonStyle(WovenIconButtonStyle())
        .help(links.isEmpty ? "Link to database" : "Edit database link")
        .popover(isPresented: $showsPopover, arrowEdge: .top) {
            DatabaseLinkPopover(
                document: $document,
                snapshot: snapshot,
                onClose: { showsPopover = false }
            )
            .environment(\.wovenTheme, theme)
        }
    }
}

private struct DatabaseLinkPopover: View {
    @Binding var document: NoteDocument
    let snapshot: DatabasesSnapshot
    let onClose: () -> Void
    @State private var sourceID = ""
    @State private var databaseID = ""
    @State private var targetTableID = ""
    @State private var sqliteQuery = ""

    private var sources: [DatabaseSource] {
        snapshot.sources.filter { !$0.databases.isEmpty }
    }

    private var databases: [AgentDatabase] {
        sources.first { $0.id == sourceID }?.databases ?? []
    }

    private var selectedDatabase: AgentDatabase? {
        databases.first { $0.databaseID == databaseID }
    }

    private var tables: [NoteTableBlock] {
        document.blocks.compactMap { block in
            guard case .table(let table) = block else { return nil }
            return table
        }
    }

    private var linkedValues: [NoteTextRun] {
        var seen = Set<String>()
        return document.blocks.flatMap { block -> [NoteTextRun] in
            guard case .richText(let text) = block else { return [] }
            return text.runs.filter {
                guard $0.databaseLink != nil, let id = $0.databaseValueID else { return false }
                return seen.insert(id).inserted
            }
        }
    }

    private var canSave: Bool {
        selectedDatabase != nil
            && !sqliteQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Database Link").font(.system(size: 14, weight: .semibold))
            if sources.isEmpty {
                Text("Create a database in Databases, then link a query here.")
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
            }
            if document.kind == .note {
                Picker("Display in", selection: $targetTableID) {
                    Text("New linked table").tag("")
                    ForEach(Array(tables.enumerated()), id: \.element.id) { index, table in
                        Text("Table \(index + 1)").tag(table.id)
                    }
                    ForEach(linkedValues, id: \.databaseValueID) { run in
                        Text("Inline value: \(run.text.isEmpty ? "(empty)" : String(run.text.prefix(24)))")
                            .tag("value:\(run.databaseValueID ?? "")")
                    }
                    if document.databaseLink != nil {
                        Text("All unlinked tables").tag("document")
                    }
                }
            }
            Picker("Device", selection: $sourceID) {
                ForEach(sources) { Text($0.name).tag($0.id) }
            }
            Picker("Database", selection: $databaseID) {
                ForEach(databases) { Text($0.name).tag($0.databaseID) }
            }
            if let selectedDatabase {
                Text(DatabaseFreshness.description(selectedDatabase))
                    .font(.system(size: 11))
                    .foregroundStyle(selectedDatabase.offline
                        ? WovenPalette.warning : WovenPalette.mutedForeground)
            }
            TextField("SQL query, for example SELECT * FROM sales", text: $sqliteQuery, axis: .vertical)
                .quietTextInput(font: .system(size: 12, design: .monospaced))
                .lineLimit(2...5)
            Text(document.kind == .html
                ? "Results are available as window.wovenMatterData. Your HTML refreshes when committed data changes."
                : targetTableID.hasPrefix("value:")
                    ? "Inline values need one row and one column. They update in place; editing their text removes the link."
                    : "Results stay linked to the database. Existing note text and other tables are preserved.")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                Button("Remove link", role: .destructive) { removeLink() }
                    .disabled(existingLink() == nil)
                Spacer()
                Button("Cancel", action: onClose)
                Button("Save") { save() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(!canSave)
            }
        }
        .padding(16)
        .frame(width: 380)
        .onAppear {
            if document.kind == .note {
                targetTableID = tables.first { $0.databaseLink != nil }?.id
                    ?? linkedValues.first.flatMap(\.databaseValueID).map { "value:\($0)" }
                    ?? (document.databaseLink == nil ? "" : "document")
            }
            loadSelectedTargetLink()
        }
        .onChange(of: targetTableID) { _, _ in loadSelectedTargetLink() }
        .onChange(of: sourceID) { _, _ in
            if !databases.contains(where: { $0.databaseID == databaseID }) {
                databaseID = databases.first?.databaseID ?? ""
            }
        }
    }

    private func loadSelectedTargetLink() {
        if let link = existingLink() {
            sourceID = link.sourceID
            databaseID = link.databaseID
            sqliteQuery = link.sqliteQuery ?? ""
        } else {
            sourceID = sources.first?.id ?? ""
            databaseID = databases.first?.databaseID ?? ""
            sqliteQuery = ""
        }
    }

    private func existingLink() -> DatabaseArtifactLink? {
        if document.kind == .note && targetTableID != "document" {
            if targetTableID.hasPrefix("value:") {
                let id = String(targetTableID.dropFirst("value:".count))
                return linkedValues.first { $0.databaseValueID == id }?.databaseLink
            }
            return tables.first { $0.id == targetTableID }?.databaseLink
        }
        return document.databaseLink
    }

    private func save() {
        let link = DatabaseArtifactLink(
            sourceID: sourceID,
            databaseID: databaseID,
            relativePath: "data.sqlite",
            sqliteQuery: sqliteQuery.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        )
        apply(link)
        onClose()
    }

    private func removeLink() {
        apply(nil)
        onClose()
    }

    private func apply(_ link: DatabaseArtifactLink?) {
        guard document.kind == .note, targetTableID != "document" else {
            document.databaseLink = link
            return
        }
        if targetTableID.hasPrefix("value:") {
            let id = String(targetTableID.dropFirst("value:".count))
            for index in document.blocks.indices {
                guard case .richText(var text) = document.blocks[index] else { continue }
                for run in text.runs.indices where text.runs[run].databaseValueID == id {
                    text.runs[run].databaseLink = link
                    if link == nil { text.runs[run].databaseValueID = nil }
                }
                document.blocks[index] = .richText(text)
            }
            return
        }
        if let index = document.blocks.firstIndex(where: { $0.id == targetTableID }),
           case .table(var table) = document.blocks[index] {
            table.databaseLink = link
            document.blocks[index] = .table(table)
        } else if let link {
            var table = NoteTableBlock(rows: 1, columns: 1, headerRow: true)
            table.databaseLink = link
            document.blocks.append(.table(table))
        }
    }
}

private extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}
#endif
