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
            let tabID = JSONValue.string(id.uuidString.lowercased())
            if let page = pages[id] {
                return .object(["tabId": tabID, "url": .string(page.url), "title": .string(page.title), "loading": .bool(page.loading)])
            }
            return syncedTabs[id].map { .object(["tabId": tabID, "url": .string($0.url), "title": .string($0.title), "loading": .bool(false)]) }
        }
    }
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
    /// The tab's localhost is `machine`'s own; nil is this Mac's. `session`
    /// is the session whose agent opened it.
    @discardableResult
    func openBrowser(url: String = "about:blank", load: Bool = true, fallback: URL? = nil,
                     machine: String? = nil, session: String? = nil) -> WMBrowserPage? {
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
            if let owner = page.machine ?? thisMachine {
                save(BrowserTab(id: id.uuidString.lowercased(), url: load ? Self.reachable(url) : "about:blank", title: "",
                                machineID: owner, sessionID: session, openedAt: Int64(Date().timeIntervalSince1970 * 1000)))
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
            reported[id] = nil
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

    /// Opens the shown tab's page, unless it could not open here before.
    func showing(_ id: UUID) {
        if !failedHere.contains(id) { activate(id) }
    }

    /// The tab's page on this Mac. A tab not open here opens at its address,
    /// with its machine; one another Mac showed since opens what that Mac
    /// showed last. Nil for a tab that no longer exists.
    @discardableResult
    func activate(_ id: UUID) -> WMBrowserPage? {
        failedHere.remove(id)
        guard let tab = syncedTabs[id] else { return pages[id] }
        let machine = elsewhere(tab.machineID)
        if let page = pages[id] {
            guard tab.shownOn != thisMachine, !tab.shownOn.isEmpty else { return page }
            if page.machine != machine {
                replacePage(id, machine: machine, url: tab.url)
            } else if page.url != tab.url {
                page.loadURL(tab.url)
            }
            return pages[id]
        }
        do {
            guard let page = try createPage(machine: machine) else { return nil }
            pages[id] = page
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

    /// The machine whose localhost a tab reaches, when it is not this Mac.
    func machine(of tab: WorkspaceAssetTabs.Tab) -> String? {
        guard case .browser(let id) = tab else { return nil }
        if let page = pages[id] { return page.machine }
        return elsewhere(syncedTabs[id]?.machineID)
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
        guard let server, let list = try? await server.call(ListBrowserTabs()) else { return }
        var listed: [UUID: BrowserTab] = [:]
        for tab in list { if let id = UUID(uuidString: tab.id) { listed[id] = tab } }
        let gone = known.subtracting(listed.keys)
        for id in gone { closedElsewhere(id) }
        knownTabs = knownTabs.subtracting(gone).union(listed.keys)
        // What this Mac has yet to record stays.
        for (id, tab) in listed where unsaved[id] == nil { syncedTabs[id] = tab }
        for tab in list { if let id = UUID(uuidString: tab.id) { tabs.add(.browser(id)) } }
        pageRevision &+= 1
    }

    private func closedElsewhere(_ id: UUID) {
        syncedTabs[id] = nil
        unsaved[id] = nil
        knownTabs.remove(id)
        if let page = pages[id] { page.close() } else { tabs.close(.browser(id)) }
    }

    /// Records where a tab is, a moment later; the latest address wins.
    private func save(_ tab: BrowserTab) {
        guard let id = UUID(uuidString: tab.id) else { return }
        syncedTabs[id] = tab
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
                    if unsaved[id] == nil, syncedTabs[id] != nil { syncedTabs[id] = saved }
                    knownTabs.insert(id)
                } catch let error as ProtocolError where error.code == .notFound {
                    // Closed on another Mac meanwhile.
                    if knownTabs.contains(id) { closedElsewhere(id) }
                } catch {}
            }
            saving = false
        }
    }

    /// What each page here last reported, so only its own navigation is recorded.
    @ObservationIgnored private var reported: [UUID: (url: String, title: String)] = [:]

    /// Records a page's address and title once it has loaded, for every Mac:
    /// only when the page here went somewhere, never because another Mac did.
    private func pageReported(_ id: UUID, _ page: WMBrowserPage) {
        guard !page.loading, !page.closing, !page.closed, var tab = syncedTabs[id] else { return }
        if let last = reported[id], last == (page.url, page.title) { return }
        reported[id] = (page.url, page.title)
        // A blank page never replaces an address.
        guard page.url != "about:blank" || tab.url == "about:blank" else { return }
        guard page.url != tab.url || (!page.title.isEmpty && page.title != tab.title) else { return }
        tab.url = page.url
        if !page.title.isEmpty { tab.title = page.title }
        tab.shownOn = thisMachine ?? tab.shownOn
        save(tab)
    }

    func close(_ tab: WorkspaceAssetTabs.Tab) {
        switch tab {
        case .note: tabs.close(tab)
        case .document(let id):
            documents.removeValue(forKey: id)
            tabs.close(tab)
        case .browser(let id):
            if let page = pages[id] { page.close(); return }
            tabs.close(tab)
            closeEverywhere(id)
        }
    }

    private func closeEverywhere(_ id: UUID) {
        guard syncedTabs.removeValue(forKey: id) != nil else { return }
        unsaved[id] = nil
        knownTabs.remove(id)
        Task { _ = try? await server?.call(CloseBrowserTab(id: id.uuidString.lowercased())) }
    }

    func focusAutomationBrowser(_ id: UUID) {
        select(.browser(id))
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
        guard let id = pages.first(where: { $0.value === page })?.key else { return }
        // A tab whose browser exists has started; it no longer needs a fallback.
        if !externalFallbacks.isEmpty, page.ready { externalFallbacks.removeValue(forKey: id) }
        pageReported(id, page)
        if !page.loading { readSignInsSoon() }
    }
    func failureReason(forTab id: UUID) -> String? { recentFailures.last { $0.id == id }?.reason }
    func browserPageDidClose(_ page: WMBrowserPage) {
        guard let id = pages.first(where: { $0.value === page })?.key else { return }
        pages.removeValue(forKey: id)
        reported[id] = nil
        // A page that could not open here leaves its tab for every Mac, and in the strip.
        let couldNotOpen = page.failureReason != nil || closingHere.remove(ObjectIdentifier(page)) != nil
        if couldNotOpen, syncedTabs[id] != nil {
            failedHere.insert(id)
            pageRevision &+= 1
        } else {
            tabs.close(.browser(id))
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
    func browserPage(_ page: WMBrowserPage, createPopup url: String) -> WMBrowserPage? {
        openBrowser(url: url, load: false, machine: page.machine)
    }
    func browserPage(_ page: WMBrowserPage, showMessage message: String) { notice = message }

    /// Website passwords are not saved yet, so there is nothing to fill.
    func browserPage(_ page: WMBrowserPage, passwordsForOrigin origin: String) -> [[String: String]] { [] }

    func browserPage(_ page: WMBrowserPage, saveUsername username: String, password: String,
                     origin: String) -> String? { nil }

    /// Chromium keeps its profiles in memory and writes nothing to disk; the
    /// shared sign-ins are kept by this Mac's server, sealed, and every
    /// profile starts with them.
    private func prepareBrowser() throws {
        // Chromium may reach for the Keychain; it must never prompt. The
        // bridge refuses to start until this process-wide policy is set.
        SecKeychainSetUserInteractionAllowed(false)
        WMBrowserRuntime.shared().darkMode = UserDefaults.standard.bool(forKey: Self.darkModeKey)
        try WMBrowserRuntime.shared().start(withProfilePath: nil)
        if WMBrowserRuntime.shared().startingCookies == nil { Task { await reloadSignIns() } }
    }

    // MARK: Sign-ins on every Mac

    @ObservationIgnored private weak var settings: SettingsStore?
    /// The cookies this Mac and its server last agreed on, by key.
    @ObservationIgnored private var signIns: [BrowserCookie.Key: BrowserCookie] = [:]
    /// Each profile's cookies at its last read, by profile ("" for this Mac's).
    @ObservationIgnored private var lastRead: [String: Set<BrowserCookie.Key>] = [:]
    /// Reads and writes of sign-ins run one at a time, in order.
    @ObservationIgnored private var signInWork: Task<Void, Never>?
    @ObservationIgnored private var signInTimer: Task<Void, Never>?
    @ObservationIgnored private var readSoon = false

    var signInSync: Bool { BrowserSignIns.enabled(settings?.values[BrowserSignIns.settingKey]) }

    private func signInStep(_ step: @escaping @MainActor () async -> Void) async {
        let previous = signInWork
        let task = Task { @MainActor in
            await previous?.value
            await step()
        }
        signInWork = task
        await task.value
    }

    /// Takes in what the server now holds: what changed since this Mac last
    /// agreed with it goes into every profile.
    func reloadSignIns() async {
        await signInStep { [self] in
            let runtime = WMBrowserRuntime.shared()
            guard signInSync, let server else {
                signIns = [:]
                lastRead = [:]
                if runtime.startingCookies == nil { runtime.startingCookies = [] }
                return
            }
            guard let list = try? await server.call(ListBrowserCookies()) else {
                if runtime.startingCookies == nil { runtime.startingCookies = [] }
                return
            }
            let held = Dictionary(list.map { ($0.key, $0) }, uniquingKeysWith: { first, _ in first })
            let changed = held.values.filter { signIns[$0.key] != $0 }
            let removed = signIns.keys.filter { held[$0] == nil }
            signIns = held
            runtime.startingCookies = held.values.map(Self.dictionary)
            if !changed.isEmpty || !removed.isEmpty {
                runtime.applyCookies(changed.map(Self.dictionary), removing: removed.map(Self.dictionary))
            }
            keepReading()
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
                await readSignIns()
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

    /// Finds what pages set or removed in any profile since the last read,
    /// and sends it to the other profiles and the server. A cookie that
    /// expired is not a removal: each Mac lets it expire.
    private func readSignIns() async {
        await signInStep { [self] in
            let runtime = WMBrowserRuntime.shared()
            guard signInSync, let server, runtime.startingCookies != nil else { return }
            let profiles: [String: [BrowserCookie]] = await withCheckedContinuation { continuation in
                runtime.readCookies { read in
                    continuation.resume(returning: read.mapValues { $0.compactMap(Self.cookie) })
                }
            }
            let now = Date().timeIntervalSince1970
            var set: [BrowserCookie.Key: BrowserCookie] = [:]
            var removed: Set<BrowserCookie.Key> = []
            for (profile, read) in profiles {
                let cookies = read.filter { !$0.isLoopback }
                let keys = Set(cookies.map(\.key))
                let before = lastRead[profile]
                // A profile that seems to have lost many cookies at once, and
                // every one of them, was not read; signing out of one site leaves others.
                if keys.isEmpty, let before, before.count >= 5 { continue }
                lastRead[profile] = keys
                for cookie in cookies where !(signIns[cookie.key].map { $0.matches(cookie, now: now) } ?? false) {
                    set[cookie.key] = cookie
                }
                for key in (before ?? []).subtracting(keys) {
                    guard let agreed = signIns[key] else { continue }
                    if let expires = agreed.expires, expires <= now + 5 { signIns[key] = nil; continue }
                    removed.insert(key)
                }
            }
            removed.subtract(set.keys)
            guard !set.isEmpty || !removed.isEmpty else { return }
            for (key, cookie) in set { signIns[key] = cookie }
            for key in removed { signIns[key] = nil }
            runtime.startingCookies = signIns.values.map(Self.dictionary)
            runtime.applyCookies(set.values.map(Self.dictionary), removing: removed.map(Self.dictionary))
            var sets = Array(set.values)[...], removals = Array(removed)[...]
            while !sets.isEmpty || !removals.isEmpty {
                let taking = min(sets.count, SaveBrowserCookies.limit)
                let request = SaveBrowserCookies(set: Array(sets.prefix(taking)),
                                                 removed: Array(removals.prefix(SaveBrowserCookies.limit - taking)))
                sets = sets.dropFirst(request.set.count)
                removals = removals.dropFirst(request.removed.count)
                _ = try? await server.call(request)
            }
        }
    }

    /// Signs out of every site: here, and on every Mac while sign-in sync is on.
    func clearSignIns() {
        WMBrowserRuntime.shared().clearCookies()
        let everywhere = signInSync
        Task {
            await signInStep { [self] in
                signIns = [:]
                lastRead = [:]
                WMBrowserRuntime.shared().startingCookies = []
                if everywhere { _ = try? await server?.call(ClearBrowserCookies()) }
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
    /// since the last read. No tab closes.
    func shutdown() async -> Bool {
        quitting = true
        let flushed = Task { await readSignIns() }
        _ = await withTaskGroup(of: Void.self) { group in
            group.addTask { await flushed.value }
            group.addTask { try? await Task.sleep(for: .seconds(2)) }
            await group.next()
            group.cancelAll()
        }
        let closed = await withCheckedContinuation { continuation in
            WMBrowserRuntime.shared().shutdown { continuation.resume(returning: $0) }
        }
        if !closed { quitting = false }
        return closed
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
