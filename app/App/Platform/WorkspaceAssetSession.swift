import AppKit
import Security
import Observation
import WovenProtocol

/// Lives above the pane's SwiftUI branches, so chat selection, resizing and
/// temporary utility screens cannot destroy browser sessions.
@MainActor @Observable
final class WorkspaceAssetSession: NSObject, @preconcurrency WMBrowserPageDelegate {
    var tabs = WorkspaceAssetTabs()
    private(set) var documents: [String: URL] = [:]
    private(set) var pages: [UUID: WMBrowserPage] = [:]
    private(set) var pageRevision = 0
    private(set) var browserPresentationRevision = 0
    var notice: String?
    var automationTabs: [JSONValue] {
        tabs.browserIDs.compactMap { id in
            pages[id].map { .object(["tabId": .string(id.uuidString.lowercased()), "url": .string($0.url),
                                    "title": .string($0.title), "loading": .bool($0.loading)]) }
        }
    }
    static let clearDataKey = "wovenmatter.browser.clear-on-launch"
    static let darkModeKey = "wovenmatter.browser.dark-mode"

    func openNote(_ id: String) {
        do { try tabs.open(.note(id)) } catch { notice = error.localizedDescription }
    }

    /// URLs must be prepared by the Library/attachment service, never taken from message text.
    func openDocument(_ url: URL, identity: String? = nil) throws {
        guard url.isFileURL,
              (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true,
              FileManager.default.isReadableFile(atPath: url.path) else {
            throw WorkspaceToolError.invalid("This file is no longer available. Open it again from the conversation or Library.")
        }
        let url = url.standardizedFileURL
        let id = documents.first(where: { $0.value == url })?.key ?? identity ?? url.path
        try tabs.open(.document(id))
        documents[id] = url
    }

    /// Addresses to open in the default browser if their tab cannot start.
    private var externalFallbacks: [UUID: URL] = [:]
    /// Why Chromium could not start recent tabs, for an agent's next action.
    private var recentFailures: [(id: UUID, reason: String)] = []

    /// `fallback` opens the address in the default browser when Chromium
    /// cannot start this tab; not when the person closes it, nor on quit.
    /// The tab's localhost is `machine`'s own; nil is this Mac's.
    @discardableResult
    func openBrowser(url: String = "about:blank", load: Bool = true, fallback: URL? = nil,
                     machine: String? = nil) -> WMBrowserPage? {
        guard tabs.browserIDs.count < WorkspaceAssetTabs.maximumBrowsers else {
            notice = WorkspaceAssetTabs.Capacity.browsers.localizedDescription
            return nil
        }
        do {
            guard let page = try createPage(machine: machine) else { return nil }
            let id = UUID()
            pages[id] = page
            try tabs.open(.browser(id))
            externalFallbacks[id] = fallback
            if load { page.loadURL(Self.reachable(url)) }
            return page
        } catch {
            notice = error.localizedDescription
            return nil
        }
    }

    /// Opens the tab's page again with its localhost on `machine`, nil for this Mac.
    func move(_ id: UUID, to machine: String?) {
        guard let old = pages[id], elsewhere(machine) != old.machine else { return }
        do {
            guard let page = try createPage(machine: machine) else { return }
            pages[id] = page
            externalFallbacks[id] = nil
            page.loadURL(old.url)
            old.close()
            pageRevision &+= 1
        } catch {
            notice = error.localizedDescription
        }
    }

    /// A server that listens on every address prints itself as `0.0.0.0`,
    /// which Chromium refuses; it answers on `localhost` too.
    private static func reachable(_ url: String) -> String {
        guard var parts = URLComponents(string: url), ["0.0.0.0", "::", "[::]"].contains(parts.host ?? "") else { return url }
        parts.host = "localhost"
        return parts.string ?? url
    }

    private func createPage(machine: String?) throws -> WMBrowserPage? {
        try prepareBrowser()
        guard let page = WMBrowserRuntime.shared().createPage() else {
            notice = "The browser is shutting down. Reopen Woven Matter to browse again."
            return nil
        }
        page.delegate = self
        page.machine = elsewhere(machine)
        if let machine = page.machine, loopbackPorts[machine] == nil { reachLoopback(of: machine) }
        return page
    }

    // MARK: Other machines' localhost

    /// This Mac's server, which carries each other machine's loopback.
    @ObservationIgnored private weak var server: ServerConnection?
    @ObservationIgnored private var serverGeneration = 0
    /// The port of this Mac's proxy for each machine whose tabs are open.
    @ObservationIgnored private var loopbackPorts: [String: Int] = [:]

    func attach(_ server: ServerConnection, connections: MachineConnections) {
        self.server = server
        connections.whenChanged { [weak self] in self?.serverChanged() }
    }

    /// A server that started again has new proxies.
    private func serverChanged() {
        guard let server, server.isConnected, server.generation != serverGeneration else { return }
        serverGeneration = server.generation
        for machine in loopbackPorts.keys { reachLoopback(of: machine) }
    }

    /// The machine a tab's localhost reaches, when it is not this Mac.
    private func elsewhere(_ machine: String?) -> String? {
        machine == server?.remote?.machine.id ? nil : machine
    }

    /// Asks this Mac's server for its proxy to `machine`'s loopback. That
    /// machine's tabs open once the browser has it; without it new ones
    /// close, and open ones wait while it is asked for again.
    private func reachLoopback(of machine: String) {
        Task { [weak self] in
            do {
                guard let server = self?.server else { throw ClientError.notConnected }
                let port = try await server.call(LoopbackProxy(machineID: machine)).port
                self?.loopbackPorts[machine] = port
                WMBrowserRuntime.shared().setLoopbackProxyPort(port, forMachine: machine)
            } catch {
                guard let self else { return }
                for page in pages.values where page.machine == machine && !page.ready { page.close() }
                guard loopbackPorts[machine] != nil, pages.values.contains(where: { $0.machine == machine }) else {
                    notice = error.localizedDescription
                    return
                }
                try? await Task.sleep(for: .seconds(5))
                reachLoopback(of: machine)
            }
        }
    }

    func close(_ tab: WorkspaceAssetTabs.Tab) {
        switch tab {
        case .note: tabs.close(tab)
        case .document(let id):
            documents.removeValue(forKey: id)
            tabs.close(tab)
        case .browser(let id): pages[id]?.close()
        }
    }

    func focusAutomationBrowser(_ id: UUID) {
        tabs.select(.browser(id))
        browserPresentationRevision &+= 1
    }

    func title(for tab: WorkspaceAssetTabs.Tab, notes: [WorkspaceNoteRecord]) -> String {
        switch tab {
        case .document(let id): documents[id]?.lastPathComponent ?? "Document"
        case .note(let id): notes.first { $0.id == id }?.displayTitle ?? "Note"
        case .browser(let id):
            pages[id].map { $0.title.isEmpty ? "New tab" : $0.title } ?? "New tab"
        }
    }

    func snapshot(notes: [WorkspaceNoteRecord], title: (WorkspaceNoteRecord) -> String) -> WorkspaceVisibleContext? {
        guard tabs.isPresented else { return nil }
        let openArtifacts = tabs.noteIDs.compactMap { id -> WorkspaceVisibleContext.Artifact? in
            guard let note = notes.first(where: { $0.id == id }) else { return nil }
            let edited = (note.updatedAt ?? note.createdAt).map { $0.formatted(.iso8601) } ?? ""
            return .init(id: id, title: title(note), revision: edited,
                         active: tabs.selected == .note(id), kind: note.kind)
        }
        let openTabs = tabs.browserIDs.compactMap { id -> WorkspaceVisibleContext.BrowserTab? in
            guard let page = pages[id] else { return nil }
            return .init(title: page.title, url: page.url, active: tabs.selected == .browser(id))
        }
        return .init(artifacts: openArtifacts, browserTabs: openTabs)
    }

    func browserPageDidChange(_ page: WMBrowserPage) {
        pageRevision &+= 1
        // A tab whose browser exists has started; it no longer needs a fallback.
        if !externalFallbacks.isEmpty, page.ready, let id = pages.first(where: { $0.value === page })?.key {
            externalFallbacks.removeValue(forKey: id)
        }
    }
    func failureReason(forTab id: UUID) -> String? { recentFailures.last { $0.id == id }?.reason }
    func browserPageDidClose(_ page: WMBrowserPage) {
        guard let id = pages.first(where: { $0.value === page })?.key else { return }
        pages.removeValue(forKey: id)
        tabs.close(.browser(id))
        guard let reason = page.failureReason else { externalFallbacks.removeValue(forKey: id); return }
        recentFailures = Array((recentFailures + [(id, reason)]).suffix(WorkspaceAssetTabs.maximumBrowsers))
        // Only while the tab was still going to the address it was opened
        // for: Stop or another address means the person changed their mind.
        if let url = externalFallbacks.removeValue(forKey: id), page.url == url.absoluteString {
            NSWorkspace.shared.open(url)
        }
    }
    /// A tab a page opens keeps its machine.
    func browserPage(_ page: WMBrowserPage, createPopup url: String) -> WMBrowserPage? {
        openBrowser(url: url, load: false, machine: page.machine)
    }
    func browserPage(_ page: WMBrowserPage, showMessage message: String) { notice = message }

    /// Website passwords are not saved yet, so there is nothing to fill.
    func browserPage(_ page: WMBrowserPage, passwordsForOrigin origin: String) -> [[String: String]] { [] }

    func browserPage(_ page: WMBrowserPage, saveUsername username: String, password: String,
                     origin: String) -> String? { nil }

    /// The browser keeps its profile in memory: a saved profile needs the
    /// Keychain, which the app does not open on its own.
    private func prepareBrowser() throws {
        if UserDefaults.standard.bool(forKey: Self.clearDataKey) {
            UserDefaults.standard.removeObject(forKey: Self.clearDataKey)
        }
        // Chromium may reach for the Keychain; it must never prompt. The
        // bridge refuses to start until this process-wide policy is set.
        SecKeychainSetUserInteractionAllowed(false)
        WMBrowserRuntime.shared().darkMode = UserDefaults.standard.bool(forKey: Self.darkModeKey)
        try WMBrowserRuntime.shared().start(withProfilePath: nil)
    }

    static func shutdown() async -> Bool {
        await withCheckedContinuation { continuation in
            WMBrowserRuntime.shared().shutdown { continuation.resume(returning: $0) }
        }
    }

    static func prepareForRestart() async -> Bool {
        await withCheckedContinuation { continuation in
            WMBrowserRuntime.shared().prepareForTermination { continuation.resume(returning: $0) }
        }
    }

    static func cancelPreparedRestart() {
        WMBrowserRuntime.shared().cancelPreparedTermination()
    }
}
