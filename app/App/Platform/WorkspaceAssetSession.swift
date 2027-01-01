import AppKit
import Security
import Observation
import WovenProtocol

/// Lives above the pane's SwiftUI branches, so chat selection, resizing and
/// temporary utility screens cannot destroy browser sessions.
@MainActor @Observable
final class WorkspaceAssetSession: NSObject, @preconcurrency WMBrowserPageDelegate {
    typealias Owner = ChatAssetStrips.Owner
    private var strips = ChatAssetStrips()
    // A draft becoming a chat doesn't replace its editor or reset its focus.
    private(set) var paneIdentity = UUID()
    var owner: Owner {
        get { strips.current }
        set {
            guard strips.current != newValue else { return }
            strips.current = newValue
            paneIdentity = UUID()
        }
    }
    var tabs: WorkspaceAssetTabs {
        get { strips[owner] }
        set { strips[owner] = newValue }
    }

    /// A note creation or file fetch started before the first send can finish
    /// after that send. Its pending tab follows the draft into its chat.
    final class AssetTarget {
        fileprivate(set) var owner: Owner
        init(_ owner: Owner) { self.owner = owner }
    }
    @ObservationIgnored private var draftTarget = AssetTarget(.draft)
    var assetTarget: AssetTarget { assetTarget(for: owner) }
    func assetTarget(for owner: Owner) -> AssetTarget { owner == .draft ? draftTarget : AssetTarget(owner) }

    func startChat(_ id: String, isActive: Bool) {
        if isActive, owner == .draft { strips.current = .chat(id) }
        draftTarget.owner = .chat(id)
        draftTarget = AssetTarget(.draft)
        for browser in strips.startChat(id) {
            guard var tab = syncedTabs[browser] else { continue }
            tab.sessionID = id
            save(tab)
        }
    }

    /// Tabs saved before the strip belonged to a chat stay out of messages
    /// and agent tab lists until the person chooses a chat for them.
    var unassigned: [UUID] { strips[.unassigned].browserIDs }

    var outsideTabs: WorkspaceAssetTabs { strips[.outside] }
    var showsOutsideBrowser = false
    @ObservationIgnored private var claiming: Set<UUID> = []

    /// Only hand a page to a chat after the server has accepted its claim.
    func bringHere(_ id: UUID) async {
        let target = owner
        guard let session = target.sessionID, unassigned.contains(id), var tab = syncedTabs[id],
              let server, claiming.insert(id).inserted else { return }
        defer { claiming.remove(id) }
        guard tabs.browserIDs.count < WorkspaceAssetTabs.maximumBrowsers else {
            notice = WorkspaceAssetTabs.Capacity.browsers.localizedDescription
            return
        }
        tab.sessionID = session
        do {
            let saved = try await server.call(SaveBrowserTab(tab: tab))
            guard syncedTabs[id] != nil else { return }
            restoreTab(id, saved)
            guard saved.sessionID == session else {
                notice = "That tab is no longer available to move here."
                return
            }
            strips[target].select(.browser(id))
            if owner == target { activate(id) }
        } catch {
            notice = "The tab could not be moved: \(error.localizedDescription)"
            await reloadTabs()
        }
    }

    func removeNote(_ id: String) { strips.removeEverywhere(.note(id)) }

    func browserIDs(for owner: Owner) -> [UUID] { strips[owner].browserIDs }

    private(set) var documents: [String: URL] = [:]
    private(set) var pages: [UUID: WMBrowserPage] = [:]
    private(set) var pageRevision = 0
    private(set) var browserPresentationRevision = 0
    var notice: String?
    func automationTabs(for owner: Owner) -> [JSONValue] {
        browserIDs(for: owner).compactMap { id in
            let tabID = JSONValue.string(id.uuidString.lowercased())
            if let page = pages[id] {
                return .object(["tabId": tabID, "url": .string(page.url), "title": .string(page.title), "loading": .bool(page.loading)])
            }
            return syncedTabs[id].map { .object(["tabId": tabID, "url": .string($0.url), "title": .string($0.title), "loading": .bool(false)]) }
        }
    }
    static let darkModeKey = "wovenmatter.browser.dark-mode"

    @ObservationIgnored private var arrivals = ArtifactArrivals()
    func receiveArtifacts(_ artifacts: [Artifact]) {
        for tab in arrivals.newTabs(in: artifacts) {
            openNote(tab.id, for: .chat(tab.chat), automatic: true)
        }
    }

    func openNote(_ id: String, for target: Owner, automatic: Bool = false) {
        do { try strips.openNote(id, for: target, automatic: automatic) }
        catch { if target == owner { notice = error.localizedDescription } }
    }

    /// URLs must be prepared by the Library/attachment service, never taken from message text.
    func openDocument(_ url: URL, identity: String? = nil, for target: Owner) throws {
        guard url.isFileURL,
              (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true,
              FileManager.default.isReadableFile(atPath: url.path) else {
            throw WorkspaceToolError.invalid("This file is no longer available. Open it again from the conversation or Library.")
        }
        let url = url.standardizedFileURL
        let id = documents.first(where: { $0.value == url })?.key ?? identity ?? url.path
        try strips[target].open(.document(id))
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
                     machine: String? = nil, for target: Owner? = nil, inBackground: Bool = false) -> WMBrowserPage? {
        let target = target ?? owner
        guard strips[target].browserIDs.count < WorkspaceAssetTabs.maximumBrowsers else {
            notice = WorkspaceAssetTabs.Capacity.browsers.localizedDescription
            return nil
        }
        do {
            guard let page = try createPage(machine: machine) else { return nil }
            let id = UUID()
            pages[id] = page
            if inBackground { strips[target].add(.browser(id)) } else { try strips[target].open(.browser(id)) }
            newTabPages.insert(ObjectIdentifier(page))
            externalFallbacks[id] = fallback
            if load { page.loadURL(Self.reachable(url)) }
            if let owner = page.machine ?? thisMachine {
                save(BrowserTab(id: id.uuidString.lowercased(), url: load ? Self.reachable(url) : "about:blank", title: "",
                                machineID: owner, sessionID: target.sessionID, openedAt: Int64(Date().timeIntervalSince1970 * 1000)))
            }
            return page
        } catch {
            notice = error.localizedDescription
            return nil
        }
    }

    /// Opens the tab's page again with its localhost on `machine`, nil for this Mac.
    func move(_ id: UUID, to machine: String?) {
        guard let old = pages[id], elsewhere(machine) != old.machine else { return }
        replacePage(id, machine: machine, url: old.url)
        if var tab = syncedTabs[id], let owner = elsewhere(machine) ?? thisMachine {
            tab.machineID = owner
            tab.url = old.url
            save(tab)
        }
    }

    private func replacePage(_ id: UUID, machine: String?, url: String) {
        guard let old = pages[id] else { return }
        do {
            guard let page = try createPage(machine: machine) else { return }
            pages[id] = page
            externalFallbacks[id] = nil
            follow(id, to: url)
            page.loadURL(url)
            old.close()
            pageRevision &+= 1
        } catch {
            notice = error.localizedDescription
        }
    }

    /// Chooses a tab; a browser tab's page opens here as `activate` says.
    func select(_ tab: WorkspaceAssetTabs.Tab) {
        tabs.select(tab)
        if case .browser(let id) = tab { activate(id) }
    }

    /// Pages that could not open here, and tabs whose page could not open
    /// here: such a tab opens again only when chosen again.
    @ObservationIgnored private var closingHere: Set<ObjectIdentifier> = []
    @ObservationIgnored private var failedHere: Set<UUID> = []
    /// Pages of tabs opened here that have yet to start: a tab whose first
    /// page cannot start closes everywhere.
    @ObservationIgnored private var newTabPages: Set<ObjectIdentifier> = []

    /// Opens the shown tab's page, unless it could not open here before.
    func showing(_ id: UUID) {
        if !failedHere.contains(id) { activate(id) }
    }

    /// The tab's page on this Mac. A tab not open here opens at its address,
    /// with its machine; one another Mac went somewhere with since this page
    /// last followed it goes there too, unless it is loading. Nil for a tab
    /// that no longer exists.
    @discardableResult
    func activate(_ id: UUID) -> WMBrowserPage? {
        failedHere.remove(id)
        guard let tab = syncedTabs[id] else { return pages[id] }
        let machine = elsewhere(tab.machineID)
        if let page = pages[id] {
            guard tab.shownOn != thisMachine, !tab.shownOn.isEmpty, !page.loading,
                  page.machine != machine || followed[id]?.row != tab.url else { return page }
            if page.machine != machine {
                replacePage(id, machine: machine, url: tab.url)
            } else {
                follow(id, to: tab.url)
                page.loadURL(tab.url)
            }
            return pages[id]
        }
        do {
            guard let page = try createPage(machine: machine) else { return nil }
            pages[id] = page
            follow(id, to: tab.url)
            page.loadURL(Self.reachable(tab.url))
            pageRevision &+= 1
            return page
        } catch {
            notice = error.localizedDescription
            return nil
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

    /// A saved link uses this Mac's normal browser profile. Its Vault page
    /// owns the preview, so it never enters the workspace or synced tab list.
    func previewVaultLink(_ url: URL) throws -> WMBrowserPage {
        guard let page = try createPage(machine: nil) else {
            throw WorkspaceToolError.invalid("Reopen Woven Matter to browse again.")
        }
        page.opensLinksInPlace = true
        page.loadURL(Self.reachable(url.absoluteString))
        return page
    }

    // MARK: Other machines' localhost

    /// This Mac's server, which carries each other machine's loopback.
    @ObservationIgnored private weak var server: ServerConnection?
    @ObservationIgnored private var serverGeneration = 0
    /// The port of this Mac's proxy for each machine whose tabs are open.
    @ObservationIgnored private var loopbackPorts: [String: Int] = [:]

    func attach(_ server: ServerConnection, connections: MachineConnections, settings: SettingsStore) {
        self.server = server
        self.settings = settings
        connections.whenChanged { [weak self] in self?.serverChanged() }
    }

    /// A server that started again has new proxies.
    private func serverChanged() {
        guard let server, server.isConnected, server.generation != serverGeneration else { return }
        serverGeneration = server.generation
        for machine in loopbackPorts.keys { reachLoopback(of: machine) }
    }

    private var thisMachine: String? { server?.remote?.machine.id }

    /// The machine a tab's localhost reaches, when it is not this Mac.
    private func elsewhere(_ machine: String?) -> String? {
        machine == thisMachine ? nil : machine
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
                for page in pages.values where page.machine == machine && !page.ready {
                    closingHere.insert(ObjectIdentifier(page))
                    page.close()
                }
                guard loopbackPorts[machine] != nil, pages.values.contains(where: { $0.machine == machine }) else {
                    notice = error.localizedDescription
                    return
                }
                try? await Task.sleep(for: .seconds(5))
                reachLoopback(of: machine)
            }
        }
    }

    // MARK: Tabs on every Mac

    /// Every browser tab as the library has it, by id.
    @ObservationIgnored private(set) var syncedTabs: [UUID: BrowserTab] = [:]
    /// Tabs this Mac has seen in the library: one that leaves it was closed on another Mac.
    @ObservationIgnored private var knownTabs: Set<UUID> = []
    /// Addresses waiting to be recorded, by tab.
    @ObservationIgnored private var unsaved: [UUID: BrowserTab] = [:]
    @ObservationIgnored private var saving = false
    /// Quitting closes every page here, which closes no tab.
    @ObservationIgnored private var quitting = false

    /// Reads the tabs again: new ones join the strip, closed ones leave it.
    func reloadTabs() async {
        // A tab recorded while the list is read is not closed for missing from it.
        let known = knownTabs
        let owners = syncedTabs.mapValues { $0.sessionID }
        guard let server, let list = try? await server.call(ListBrowserTabs()) else { return }
        var listed: [UUID: BrowserTab] = [:]
        for tab in list { if let id = UUID(uuidString: tab.id), !closing.contains(id) { listed[id] = tab } }
        for id in closing where !list.contains(where: { $0.id == id.uuidString.lowercased() }) { closing.remove(id) }
        for id in closing { sendClose(id) }
        let gone = known.subtracting(listed.keys)
        for id in gone { closedElsewhere(id) }
        knownTabs = knownTabs.subtracting(gone).union(listed.keys)
        // What this Mac has yet to record stays.
        for tab in listed.values.sorted(by: { $0.openedAt < $1.openedAt }) {
            guard let id = UUID(uuidString: tab.id) else { continue }
            // Ignore only a list overtaken by a local change, not every
            // future update after a failed claim or deletion on another Mac.
            guard (owners[id] ?? nil) == syncedTabs[id]?.sessionID else { continue }
            if unsaved[id] != nil, tab.sessionID == syncedTabs[id]?.sessionID { continue }
            restoreTab(id, tab)
        }
        pageRevision &+= 1
    }

    private func restoreTab(_ id: UUID, _ tab: BrowserTab) {
        let target = Owner(savedSession: tab.sessionID)
        if let old = strips.owner(of: id), old != target {
            // Never carry a live page, unsent form data or a running agent's
            // connection into another strip. Keep the synced URL for recovery.
            unsaved[id] = nil
            followed[id] = nil
            externalFallbacks[id] = nil
            failedHere.remove(id)
            if let page = pages.removeValue(forKey: id) {
                newTabPages.remove(ObjectIdentifier(page))
                closingHere.remove(ObjectIdentifier(page))
                page.close()
            }
        }
        syncedTabs[id] = tab
        strips.restore(id, to: target)
    }

    private func closedElsewhere(_ id: UUID) {
        syncedTabs[id] = nil
        unsaved[id] = nil
        knownTabs.remove(id)
        if let page = pages[id] { page.close() } else { strips.removeEverywhere(.browser(id)) }
    }

    /// Records where a tab is, a moment later; the latest address wins.
    private func save(_ tab: BrowserTab) {
        guard let id = UUID(uuidString: tab.id) else { return }
        syncedTabs[id] = tab
        // A draft has no chat id yet. Publish its pages only once it starts.
        if tab.sessionID == nil, strips.owner(of: id) == .draft { return }
        unsaved[id] = tab
        guard !saving else { return }
        saving = true
        Task {
            try? await Task.sleep(for: .milliseconds(300))
            while let (id, tab) = unsaved.first {
                unsaved[id] = nil
                guard let server else { break }
                do {
                    let saved = try await server.call(SaveBrowserTab(tab: tab))
                    if unsaved[id] == nil, syncedTabs[id] != nil, syncedTabs[id]?.sessionID == tab.sessionID {
                        restoreTab(id, saved)
                    }
                    knownTabs.insert(id)
                } catch let error as ProtocolError where error.code == .notFound {
                    // Closed on another Mac meanwhile.
                    if knownTabs.contains(id) { closedElsewhere(id) }
                } catch {}
            }
            saving = false
        }
    }

    /// For each page here: the tab's address it last followed or recorded
    /// (`row`), and where the page itself last was (`page`, nil until the
    /// load that following started ends, which is where that address led;
    /// `started` once that load was seen).
    @ObservationIgnored private var followed: [UUID: (row: String, page: String?, started: Bool)] = [:]

    private func follow(_ id: UUID, to url: String) { followed[id] = (url, nil, false) }

    /// Records a page's address once it has loaded, for every Mac: only when
    /// the page here went somewhere itself, never where following another
    /// Mac led it. Its title is recorded while this Mac shows the tab.
    private func pageReported(_ id: UUID, _ page: WMBrowserPage) {
        guard !page.closing, !page.closed, var tab = syncedTabs[id] else { return }
        if let last = followed[id], last.page == nil {
            // Reports before the load starts are the page as it was.
            if page.loading { followed[id]?.started = true } else if last.started { followed[id]?.page = page.url }
            return
        }
        guard !page.loading else { return }
        if followed[id]?.page != page.url {
            followed[id] = (page.url, page.url, true)
            // A blank page never replaces an address.
            guard page.url != "about:blank" || tab.url == "about:blank" else { return }
            tab.url = page.url
            if !page.title.isEmpty { tab.title = page.title }
            tab.shownOn = thisMachine ?? tab.shownOn
            save(tab)
            return
        }
        guard tab.shownOn == thisMachine, !page.title.isEmpty, page.title != tab.title else { return }
        tab.title = page.title
        save(tab)
    }

    func close(_ tab: WorkspaceAssetTabs.Tab) {
        switch tab {
        case .note: tabs.close(tab)
        case .document(let id):
            tabs.close(tab)
            if !strips.contains(tab) { documents.removeValue(forKey: id) }
        case .browser(let id):
            if let page = pages[id] { page.close(); return }
            strips.removeEverywhere(tab)
            closeEverywhere(id)
        }
    }

    private func closeEverywhere(_ id: UUID) {
        guard let tab = syncedTabs.removeValue(forKey: id), tab.sessionID != nil || knownTabs.contains(id) else { return }
        unsaved[id] = nil
        knownTabs.remove(id)
        closing.insert(id)
        sendClose(id)
    }

    /// Tabs closed here that the server has yet to close: each is asked
    /// again whenever the tabs are read, and never comes back meanwhile.
    @ObservationIgnored private var closing: Set<UUID> = []

    private func sendClose(_ id: UUID) {
        Task {
            if (try? await server?.call(CloseBrowserTab(id: id.uuidString.lowercased()))) != nil { closing.remove(id) }
        }
    }

    func focusAutomationBrowser(_ id: UUID, for target: Owner) {
        strips[target].select(.browser(id))
        activate(id)
        guard target == owner else { return }
        browserPresentationRevision &+= 1
    }

    func title(for tab: WorkspaceAssetTabs.Tab, notes: [WorkspaceNoteRecord]) -> String {
        switch tab {
        case .document(let id): documents[id]?.lastPathComponent ?? "Document"
        case .note(let id): notes.first { $0.id == id }?.displayTitle ?? "Note"
        case .browser(let id):
            [pages[id]?.title, syncedTabs[id]?.title].compactMap { $0 }.first { !$0.isEmpty } ?? "New tab"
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
            let active = tabs.selected == .browser(id)
            if let page = pages[id] { return .init(title: page.title, url: page.url, active: active) }
            return syncedTabs[id].flatMap { .init(title: $0.title, url: $0.url, active: active) }
        }
        return .init(artifacts: openArtifacts, browserTabs: openTabs)
    }

    func browserPageDidChange(_ page: WMBrowserPage) {
        pageRevision &+= 1
        if !page.loading { readSignInsSoon() }
        guard let id = pages.first(where: { $0.value === page })?.key else { return }
        // A tab whose browser exists has started; it no longer needs a fallback.
        if !externalFallbacks.isEmpty, page.ready { externalFallbacks.removeValue(forKey: id) }
        if page.ready { newTabPages.remove(ObjectIdentifier(page)) }
        pageReported(id, page)
    }
    func failureReason(forTab id: UUID) -> String? { recentFailures.last { $0.id == id }?.reason }
    func browserPageDidClose(_ page: WMBrowserPage) {
        guard let id = pages.first(where: { $0.value === page })?.key else {
            // A preview can close or fail while Chromium is starting.
            pageRevision &+= 1
            return
        }
        pages.removeValue(forKey: id)
        followed[id] = nil
        // A page that could not open here leaves a tab that was there before
        // it for every Mac, and in the strip.
        let couldNotOpen = page.failureReason != nil || closingHere.remove(ObjectIdentifier(page)) != nil
        let newTab = newTabPages.remove(ObjectIdentifier(page)) != nil
        if couldNotOpen, !newTab, syncedTabs[id] != nil {
            failedHere.insert(id)
            pageRevision &+= 1
        } else {
            strips.removeEverywhere(.browser(id))
            if !quitting { closeEverywhere(id) }
        }
        guard let reason = page.failureReason else { externalFallbacks.removeValue(forKey: id); return }
        recentFailures = Array((recentFailures + [(id, reason)]).suffix(WorkspaceAssetTabs.maximumBrowsers))
        // Only while the tab was still going to the address it was opened
        // for: Stop or another address means the person changed their mind.
        if let url = externalFallbacks.removeValue(forKey: id), page.url == url.absoluteString {
            NSWorkspace.shared.open(url)
        }
    }
    /// A tab a page opens keeps its machine.
    func browserPage(_ page: WMBrowserPage, createPopup url: String, inBackground: Bool) -> WMBrowserPage? {
        // A preview has no tab strip. Do not silently create a workspace tab.
        guard let id = pages.first(where: { $0.value === page })?.key, let target = strips.owner(of: id) else {
            notice = "Open this link in your default browser to use pop-up windows."
            return nil
        }
        return openBrowser(url: url, load: false, machine: page.machine, for: target, inBackground: inBackground)
    }
    func browserPage(_ page: WMBrowserPage, searchForText text: String) {
        if let url = BrowserAddress.search(for: text) {
            guard let id = pages.first(where: { $0.value === page })?.key, let target = strips.owner(of: id) else {
                page.loadURL(url.absoluteString)
                return
            }
            openBrowser(url: url.absoluteString, machine: page.machine, for: target)
        }
    }
    func browserPage(_ page: WMBrowserPage, showMessage message: String) { notice = message }

    /// Website passwords are not saved yet, so there is nothing to fill.
    func browserPage(_ page: WMBrowserPage, passwordsForOrigin origin: String) -> [[String: String]] { [] }

    func browserPage(_ page: WMBrowserPage, saveUsername username: String, password: String,
                     origin: String) -> String? { "Website passwords cannot be saved." }

    /// Chromium keeps its profiles in memory and writes nothing to disk; the
    /// shared sign-ins are kept by this Mac's server, sealed, and every
    /// profile starts with them.
    private func prepareBrowser() throws {
        // Chromium may reach for the Keychain; it must never prompt. The
        // bridge refuses to start until this process-wide policy is set.
        SecKeychainSetUserInteractionAllowed(false)
        WMBrowserRuntime.shared().darkMode = UserDefaults.standard.bool(forKey: Self.darkModeKey)
        try WMBrowserRuntime.shared().start(withProfilePath: nil)
        if !browsing {
            browsing = true
            Task { await reloadSignIns() }
        }
    }

    // MARK: Sign-ins on every Mac

    @ObservationIgnored private weak var settings: SettingsStore?
    /// Whether the browser has started: sign-ins are read only once it has.
    @ObservationIgnored private var browsing = false
    /// The cookies this Mac and its server last agreed on, by key; nil until
    /// they first have, and while sign-in sync is off.
    @ObservationIgnored private var signIns: [BrowserCookie.Key: BrowserCookie]?
    /// Each profile's cookies at its last read, by profile ("" for this Mac's).
    @ObservationIgnored private var lastRead: [String: Set<BrowserCookie.Key>] = [:]
    /// Reads and writes of sign-ins run one at a time, in order.
    @ObservationIgnored private var signInWork: Task<Void, Never>?
    @ObservationIgnored private var signInTimer: Task<Void, Never>?
    @ObservationIgnored private var readSoon = false

    var signInSync: Bool { BrowserSignIns.enabled(settings?.values[BrowserSignIns.settingKey]) }

    /// The key the server keeps for this program in the Keychain; showing it
    /// is how this window gets the sign-ins.
    @ObservationIgnored private var cachedWindowKey: (machine: String, key: String)?
    private var windowKey: String? {
        guard let machine = thisMachine else { return nil }
        if let cached = cachedWindowKey, cached.machine == machine { return cached.key }
        guard let key = ServerEntry.browserWindowKey(machine: machine) else { return nil }
        cachedWindowKey = (machine, key.base64EncodedString())
        return cachedWindowKey?.key
    }

    private func signInStep(_ step: @escaping @MainActor () async -> Void) async {
        let previous = signInWork
        let task = Task { @MainActor in
            await previous?.value
            await step()
        }
        signInWork = task
        await task.value
    }

    /// Takes in what the server now holds.
    func reloadSignIns() async {
        guard browsing else { return }
        await signInStep { [self] in
            let runtime = WMBrowserRuntime.shared()
            guard signInSync, let server, let key = windowKey,
                  let list = try? await server.call(ListBrowserCookies(key: key)) else {
                if !signInSync {
                    signIns = nil
                    lastRead = [:]
                    runtime.startingCookies = []
                } else {
                    // The server or window key may not be ready at launch.
                    // Without a first agreement every subsequent read is a no-op.
                    cachedWindowKey = nil
                    keepReading()
                    if runtime.startingCookies == nil { runtime.startingCookies = [] }
                }
                return
            }
            agree(on: list)
            keepReading()
        }
    }

    /// Makes what the server holds this Mac's agreement, and puts what changed
    /// since the last one into every profile.
    private func agree(on list: [BrowserCookie], submitted: Set<BrowserCookie.Key> = [],
                       profiles: [String: [BrowserCookie]] = [:]) {
        let held = Dictionary(list.map { ($0.key, $0) }, uniquingKeysWith: { first, _ in first })
        let before = signIns ?? [:]
        signIns = held
        let runtime = WMBrowserRuntime.shared()
        // Newly unblocked profiles import the complete list themselves.
        let started = runtime.cookieProfiles
        runtime.startingCookies = held.values.map(Self.dictionary)
        for profile in started {
            let updates = BrowserSignIns.updates(previous: before, held: held, submitted: submitted,
                                                observed: profiles[profile])
            if !updates.setting.isEmpty || !updates.removing.isEmpty {
                runtime.applyCookies(updates.setting.map(Self.dictionary), removing: updates.removing.map(Self.dictionary),
                                     toProfile: profile)
            }
        }
    }

    /// Reads every profile now and then while sign-in sync is on.
    private func keepReading() {
        guard signInTimer == nil else { return }
        signInTimer = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(3))
                guard let self else { return }
                guard signInSync else { signInTimer = nil; return }
                if signIns == nil { await reloadSignIns() }
                else { await readSignIns() }
            }
        }
    }

    /// A page finished loading: it may have signed in or out.
    private func readSignInsSoon() {
        guard signInSync, !readSoon else { return }
        readSoon = true
        Task {
            try? await Task.sleep(for: .milliseconds(500))
            readSoon = false
            await readSignIns()
        }
    }

    /// Finds what pages set or removed in any profile since the last read
    /// and sends it to the server, which answers what every Mac now shares.
    /// A cookie that expired is not a removal: each Mac lets it expire.
    private func readSignIns() async {
        await signInStep { [self] in
            let runtime = WMBrowserRuntime.shared()
            guard signInSync, let server, let key = windowKey, var agreed = signIns else { return }
            let profiles: [String: [BrowserCookie]] = await withCheckedContinuation { continuation in
                runtime.readCookies { read in
                    continuation.resume(returning: read.mapValues { $0.compactMap(Self.cookie) })
                }
            }
            let now = Date().timeIntervalSince1970
            var changes: [BrowserCookie.Key: BrowserCookieChange] = [:]
            var removals: [BrowserCookie.Key: BrowserCookieChange] = [:]
            var reads = lastRead
            var lost = false
            for (profile, read) in profiles {
                let delta = BrowserSignIns.changes(in: read, last: lastRead[profile] ?? [], agreed: &agreed, now: now)
                reads[profile] = delta.keys
                if delta.lost { lost = true }
                for change in delta.changes {
                    if change.cookie == nil { removals[change.key] = change }
                    else { changes[change.key] = change }
                }
            }
            signIns = agreed
            if lost { runtime.applyCookies(agreed.values.map(Self.dictionary), removing: []) }
            let all = Array(changes.values) + removals.filter { changes[$0.key] == nil }.map(\.value)
            guard !all.isEmpty else {
                lastRead = reads
                return
            }
            var answer: [BrowserCookie]?
            for start in stride(from: 0, to: all.count, by: SaveBrowserCookies.limit) {
                let chunk = Array(all[start..<min(start + SaveBrowserCookies.limit, all.count)])
                guard let reply = try? await server.call(SaveBrowserCookies(key: key, changes: chunk)) else { return }
                answer = reply
            }
            lastRead = reads
            if let answer { agree(on: answer, submitted: Set(all.map(\.key)), profiles: profiles) }
        }
    }

    /// Signs out of every site: here, and on every Mac while sign-in sync is on.
    func clearSignIns() {
        WMBrowserRuntime.shared().clearCookies()
        let everywhere = signInSync
        Task {
            await signInStep { [self] in
                lastRead = [:]
                guard everywhere, signIns != nil, let server, let key = windowKey else {
                    WMBrowserRuntime.shared().startingCookies = []
                    return
                }
                do {
                    _ = try await server.call(ClearBrowserCookies(key: key))
                    agree(on: [])
                } catch {
                    // The sign-ins stay on every Mac, so this one gets them back.
                    if let held = signIns { WMBrowserRuntime.shared().applyCookies(held.values.map(Self.dictionary), removing: []) }
                    notice = error.localizedDescription
                }
            }
        }
    }

    private static func dictionary(_ cookie: BrowserCookie) -> [String: Any] {
        var result: [String: Any] = ["name": cookie.name, "value": cookie.value, "domain": cookie.domain, "path": cookie.path,
                                     "secure": cookie.secure, "httpOnly": cookie.httpOnly,
                                     "sameSite": cookie.sameSite, "priority": cookie.priority]
        result["expires"] = cookie.expires
        return result
    }

    private static func dictionary(_ key: BrowserCookie.Key) -> [String: Any] {
        ["name": key.name, "domain": key.domain, "path": key.path]
    }

    nonisolated private static func cookie(_ read: [AnyHashable: Any]) -> BrowserCookie? {
        guard let name = read["name"] as? String, let value = read["value"] as? String,
              let domain = read["domain"] as? String, let path = read["path"] as? String else { return nil }
        return BrowserCookie(name: name, value: value, domain: domain, path: path,
                             secure: read["secure"] as? Bool ?? false, httpOnly: read["httpOnly"] as? Bool ?? false,
                             sameSite: read["sameSite"] as? Int ?? 0, priority: read["priority"] as? Int ?? 1,
                             expires: read["expires"] as? Double)
    }

    /// Closes every page for quit, first sending the server what pages set
    /// since the last read, for at most two seconds. No tab closes.
    func shutdown() async -> Bool {
        quitting = true
        let flushed = Task { await readSignIns() }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let once = Once(continuation)
            Task { await flushed.value; once.resume() }
            Task { try? await Task.sleep(for: .seconds(2)); once.resume() }
        }
        let closed = await withCheckedContinuation { continuation in
            WMBrowserRuntime.shared().shutdown { continuation.resume(returning: $0) }
        }
        if !closed { quitting = false }
        return closed
    }
}

/// Resumes a continuation the first time it is asked.
@MainActor private final class Once {
    private var continuation: CheckedContinuation<Void, Never>?
    init(_ continuation: CheckedContinuation<Void, Never>) { self.continuation = continuation }
    func resume() {
        continuation?.resume()
        continuation = nil
    }
}
