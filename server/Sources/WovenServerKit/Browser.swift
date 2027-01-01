import Foundation
import WovenLibrary
import WovenProtocol
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

/// The in-app browser's tabs, one set for every Mac, and the sign-ins its
/// pages share (ARCHITECTURE: the in-app browser). Each cookie is sealed for
/// each eligible machine. Only this Mac's own window, which
/// shows the key the Keychain gives only to this program, reads them, opened,
/// while sign-in sync is on.
actor BrowserStore {
  private let library: Library
  private let secrets: Secrets
  /// Cookies opened from this machine's rows, by row id, with the stamp each was opened at.
  private var opened: [String: (stamp: String, cookie: BrowserCookie)] = [:]
  /// The machines that have been given a copy of every cookie this one holds.
  private var sealedFor: Set<String>?

  init(library: Library, secrets: Secrets) {
    self.library = library
    self.secrets = secrets
  }

  nonisolated var machineID: String { library.machineID }

  // MARK: Tabs

  func tabs() async throws -> [BrowserTab] {
    try await library.rows("browser_tabs").map(Self.tab).sorted { ($0.openedAt, $0.id) < ($1.openedAt, $1.id) }
  }

  /// Opens a tab or records its address, as this machine's page shows it.
  /// The address keeps no user information or fragment.
  func save(_ tab: BrowserTab) async throws -> BrowserTab {
    guard Self.validID(tab.id) else { throw ProtocolError(.badRequest, "A browser tab needs an identifier.") }
    guard let url = Self.address(tab.url) else { throw ProtocolError(.badRequest, "A browser tab's address must be HTTP(S).") }
    guard try await library.machine(tab.machineID) != nil else { throw ProtocolError(.notFound, "No machine \(tab.machineID).") }
    let current = try await library.row("browser_tabs", id: tab.id)
    if current?.deleted == true { throw ProtocolError(.notFound, "That tab was closed.") }
    var values: [String: SQLValue] = [
      "url": .text(url), "title": .text(String(tab.title.prefix(1000))), "machine_id": .text(tab.machineID),
      "shown_on": .text(machineID),
    ]
    // A person can bring an older, unassigned tab into a chat. A later
    // navigation (including from an older Mac) never changes its chat.
    if current.flatMap(Self.tab)?.sessionID == nil, let owner = tab.sessionID {
      values["session_id"] = .text(owner)
    }
    if current == nil { values["opened_at"] = .integer(tab.openedAt) }
    do {
      try await library.put("browser_tabs", id: tab.id, values)
    } catch let error as LibraryError where error.kind == .notFound {
      throw ProtocolError(.notFound, "That tab was closed.")
    }
    guard let row = try await library.row("browser_tabs", id: tab.id) else { throw ProtocolError(.notFound, "That tab was closed.") }
    return Self.tab(row)
  }

  func close(_ id: String) async throws {
    try await library.delete("browser_tabs", id: id)
  }

  private static func validID(_ id: String) -> Bool {
    !id.isEmpty && id.count <= 64 && id.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }
  }

  /// An HTTP(S) address without user information or fragment, or `about:blank`.
  static func address(_ url: String) -> String? {
    if url == "about:blank" { return url }
    guard url.utf8.count <= 16384, var parts = URLComponents(string: url),
          ["http", "https"].contains(parts.scheme?.lowercased() ?? ""), parts.host?.isEmpty == false else { return nil }
    parts.user = nil
    parts.password = nil
    parts.fragment = nil
    return parts.string
  }

  private static func tab(_ row: SyncRow) -> BrowserTab {
    func text(_ name: String) -> String? { if case .text(let value)? = row.values[name] { value } else { nil } }
    let opened: Int64 = if case .integer(let value)? = row.values["opened_at"] { value } else { 0 }
    return BrowserTab(id: row.id, url: text("url") ?? "about:blank", title: text("title") ?? "",
                      machineID: text("machine_id") ?? "", sessionID: text("session_id"),
                      shownOn: text("shown_on") ?? "", openedAt: opened)
  }

  // MARK: Sign-ins

  /// Whether sign-in sync is on: the synced setting, on when unset.
  func enabled() async -> Bool {
    BrowserSignIns.enabled((try? await library.setting(BrowserSignIns.settingKey))?.value)
  }

  /// The cookies sealed for this Mac, opened, but no expired one: each Mac
  /// lets a cookie expire, so another's newer copy is never cleared for it.
  /// Refused while sync is off.
  func cookies() async throws -> [BrowserCookie] {
    try await requireEnabled()
    let now = Date().timeIntervalSince1970
    return try await held().values.map(\.cookie).filter { !$0.isLoopback && !($0.expires.map { $0 < now } ?? false) }
  }

  /// Seals what the browser set and clears what it removed, for every
  /// machine, in one write, and answers what is shared now. A change made
  /// against a cookie this machine no longer holds is dropped: another Mac
  /// changed it since. Loopback cookies are left out.
  func save(_ changes: [BrowserCookieChange]) async throws -> [BrowserCookie] {
    guard changes.count <= SaveBrowserCookies.limit else {
      throw ProtocolError(.badRequest, "Send at most \(SaveBrowserCookies.limit) changes at once.")
    }
    try await requireEnabled()
    let held = try await held()
    var setting: [(name: String, cookie: BrowserCookie)] = []
    var clearing: Set<String> = []
    for change in changes where held[change.key]?.cookie == change.was && Self.shareable(change) {
      if let cookie = change.cookie { setting.append((Self.rowName(change.key), cookie)) } else { clearing.insert(Self.rowName(change.key)) }
    }
    try await write(cookies: setting, clearing: clearing)
    return try await cookies()
  }

  /// Clears every shared sign-in on every machine.
  func clear() async throws {
    opened.removeAll()
    sealedFor = nil
    var names: Set<String> = []
    for row in try await library.rows("browser_cookies") {
      if case .text(let name)? = row.values["name"], row.values["sealed"] != .null { names.insert(name) }
    }
    try await write(cookies: [], clearing: names)
  }

  /// While sign-in sync is off the shared sign-ins are cleared, so turning it
  /// on starts from what each Mac's browser holds; while it is on, a Mac
  /// that joined gets its copy.
  func libraryChanged() async {
    if await enabled() {
      try? await reconcileRecipients()
    } else {
      try? await clear()
    }
  }

  /// Backfill a newly granted Linux host. Revocation clears
  /// the sealed copies even across a server restart. A later explicit grant
  /// can repopulate a cleared row, but a site sign-out must stay cleared.
  private func reconcileRecipients() async throws {
    let machines = try await recipients()
    let linux = try await library.machines().filter { $0.platform == .linux }
    for host in linux where !machines.contains(host.id) {
      guard try await library.setting(BackgroundAccess.key(machine: host.id))?.value.bool == false else { continue }
      let ids = try await library.rows("browser_cookies", where: "machine_id", is: .text(host.id))
        .filter { $0.values["sealed"] != .null }.map(\.id)
      if !ids.isEmpty { try await library.put("browser_cookies", rows: [], deleting: ids) }
    }
    // A late sync can bring sealed copies from an offline Mac even after
    // the grant was withdrawn. Always scrub those before taking the fast path.
    guard machines != sealedFor else { return }
    guard machines.contains(machineID) else { opened.removeAll(); sealedFor = machines; return }
    var grants = [String: String]()
    for host in linux where machines.contains(host.id) {
      grants[host.id] = try await library.row("settings", id: BackgroundAccess.key(machine: host.id))?.stamp
    }
    guard let rows = try? await library.rows("browser_cookies", where: "machine_id", is: .text(machineID)) else { return }
    var writes: [(id: String, values: [String: SQLValue])] = []
    for row in rows {
      guard case .text(let name)? = row.values["name"], case .blob(let sealed)? = row.values["sealed"],
            let value = try? await secrets.open(sealed, name: Self.sealName(name)) else { continue }
      var missing: Set<String> = []
      for machine in machines where machine != machineID {
        if let row = try await library.row("browser_cookies", id: "\(name):\(machine)") {
          guard row.values["sealed"] == .null, let grant = grants[machine], row.stamp < grant else { continue }
        }
        missing.insert(machine)
      }
      guard !missing.isEmpty, let copies = try? await secrets.seal(value, name: Self.sealName(name), for: missing) else { continue }
      writes += copies.map { ("\(name):\($0.key)", ["name": .text(name), "machine_id": .text($0.key), "sealed": .blob($0.value)]) }
    }
    if !writes.isEmpty { try await library.put("browser_cookies", rows: writes) }
    sealedFor = machines
  }

  /// Whether `shown` is the window's key, compared in constant time.
  func isWindowKey(_ shown: Data) async -> Bool {
    guard let key = try? await secrets.browserWindowKey(), key.count == shown.count else { return false }
    return zip(key, shown).reduce(UInt8(0)) { $0 | ($1.0 ^ $1.1) } == 0
  }

  private func requireEnabled() async throws {
    if MachinePlatform.current == .linux, try await !allowed() {
      throw ProtocolError(.refused, "Background browser access is disabled.")
    }
    guard await enabled() else { throw ProtocolError(.refused, "Sign-in sync is off.") }
  }

  /// Whether a change may be shared: not a loopback cookie, its cookie
  /// under its own key, and of a size a browser keeps.
  private static func shareable(_ change: BrowserCookieChange) -> Bool {
    guard !change.key.domain.isEmpty, !isLoopbackHost(change.key.domain.hasPrefix(".") ? String(change.key.domain.dropFirst()) : change.key.domain) else { return false }
    guard let cookie = change.cookie else { return true }
    return cookie.key == change.key && cookie.domain.utf8.count <= 255 && cookie.path.utf8.count <= 1024
      && cookie.name.utf8.count + cookie.value.utf8.count <= 8192
  }

  // MARK: Rows

  /// This machine's cookie rows, opened, by cookie, with each row's name.
  private func held() async throws -> [BrowserCookie.Key: (name: String, cookie: BrowserCookie)] {
    var held: [BrowserCookie.Key: (name: String, cookie: BrowserCookie)] = [:]
    var seen: Set<String> = []
    for row in try await library.rows("browser_cookies", where: "machine_id", is: .text(machineID)) {
      guard case .text(let name)? = row.values["name"], case .blob(let sealed)? = row.values["sealed"] else { continue }
      seen.insert(row.id)
      let cookie: BrowserCookie
      if let cached = opened[row.id], cached.stamp == row.stamp {
        cookie = cached.cookie
      } else {
        guard let data = try? await secrets.open(sealed, name: Self.sealName(name)),
              let decoded = try? JSONDecoder().decode(BrowserCookie.self, from: data) else { continue }
        cookie = decoded
        opened[row.id] = (row.stamp, cookie)
      }
      if name == Self.rowName(cookie.key) { held[cookie.key] = (name, cookie) }
    }
    opened = opened.filter { seen.contains($0.key) }
    return held
  }

  /// What a sealed value is bound to, so it opens only as its own row.
  private static func sealName(_ name: String) -> String { "browser-cookie:" + name }

  /// A cookie's row name: a digest of its domain, path and name.
  private static func rowName(_ key: BrowserCookie.Key) -> String {
    let identity = Data([key.domain.lowercased(), key.path, key.name].joined(separator: "\u{0}").utf8)
    return SHA256.hash(data: identity).map { String(format: "%02x", $0) }.joined()
  }

  func allowed(channel: String? = nil) async throws -> Bool {
    guard !library.isRemoved,
          try await library.setting(BackgroundAccess.key(machine: machineID))?.value.bool == true else { return false }
    guard let channel else { return true }
    return try await library.setting(BackgroundAccess.key(machine: machineID, channel: channel))?.value.bool == true
  }

  func needsCheck(_ change: SetBackgroundAccess) async throws -> Bool {
    guard change.enabled, change.channel == nil else { return false }
    return try await library.machine(change.machine)?.platform == .linux
  }

  func grant(_ change: SetBackgroundAccess) async throws {
    guard try await library.machine(change.machine) != nil,
          !change.machine.contains("."), change.channel?.isEmpty != true else {
      throw ProtocolError(.badRequest, "Choose an existing machine.")
    }
    let key = BackgroundAccess.key(machine: change.machine, channel: change.channel)
    _ = try await library.setSetting(key, to: .bool(change.enabled))
  }

  /// Desktop profiles are always eligible. A Linux host needs explicit consent.
  private func recipients() async throws -> Set<String> {
    var result = Set<String>()
    for machine in try await library.machines() {
      if machine.platform == .mac { result.insert(machine.id) }
      else if try await library.setting(BackgroundAccess.key(machine: machine.id))?.value.bool == true {
        result.insert(machine.id)
      }
    }
    return try await secrets.sealableMachines().intersection(result)
  }

  /// Seals each cookie under its name for every recipient, and clears each name in
  /// `clearing` for every machine that has a row of it.
  private func write(cookies: [(name: String, cookie: BrowserCookie)], clearing: Set<String>) async throws {
    guard !cookies.isEmpty || !clearing.isEmpty else { return }
    let destinations = try await recipients()
    var rows: [(id: String, values: [String: SQLValue])] = []
    for (name, cookie) in cookies {
      let value = try JSONEncoder().encode(cookie)
      for (machine, sealed) in try await secrets.seal(value, name: Self.sealName(name), for: destinations) {
        rows.append(("\(name):\(machine)", ["name": .text(name), "machine_id": .text(machine), "sealed": .blob(sealed)]))
      }
    }
    let writing = Set(cookies.map(\.name))
    var deleting: [String] = []
    let machines = try await secrets.sealableMachines()
    for name in clearing.subtracting(writing) {
      for machine in machines {
        let id = "\(name):\(machine)"
        if let row = try await library.row("browser_cookies", id: id), row.values["sealed"] != .null { deleting.append(id) }
      }
    }
    guard !rows.isEmpty || !deleting.isEmpty else { return }
    try await library.put("browser_cookies", rows: rows, deleting: deleting)
  }
}

func registerBrowser(_ router: inout Router, browser: BrowserStore, background: BackgroundBrowsers, peers: PeerSync) {
  /// Only this Mac's own window reads or writes its browser's tabs.
  @Sendable func ownWindow(_ caller: Caller) throws {
    guard case .local = caller.origin, caller.hello.role == .ui else {
      throw ProtocolError(.refused, "Only this machine's own window uses its browser.")
    }
  }
  /// Sign-ins go only to the window that shows the key the Keychain keeps
  /// for this program, never to another program of the same user.
  @Sendable func signedWindow(_ caller: Caller, _ key: String) async throws {
    try ownWindow(caller)
    guard MachinePlatform.current == .mac, let shown = Data(base64Encoded: key), await browser.isWindowKey(shown) else {
      throw ProtocolError(.refused, "Only Woven Matter's own window uses its sign-ins.")
    }
  }
  router.on(SetBackgroundAccess.self) { request, caller in
    try await signedWindow(caller, request.key)
    if try await browser.needsCheck(request) {
      guard let peer = await peers.client(for: request.machine) else {
        throw ProtocolError(.notFound, "Connect the machine first so Woven Matter can check Chromium.")
      }
      _ = try await peer.call(CheckBackgroundBrowser(), timeout: .seconds(20))
    }
    try await browser.grant(request)
    return Done()
  }
  router.on(CheckBackgroundBrowser.self) { _, caller in
    guard case .tailnet = caller.origin, caller.hello.role == .server, caller.hello.machine.platform == .mac,
          MachinePlatform.current == .linux, let node = Resources.node else {
      throw ProtocolError(.refused, "Browser check unavailable.")
    }
    let script = Resources.defaultAgent.appendingPathComponent("src/background-browser.mjs")
    let check = await ChildProcess.run(node, [script.path, "--check"], mergeErrors: false, timeout: .seconds(15))
    guard check.status == 0 else {
      let message = check.output.trimmingCharacters(in: .whitespacesAndNewlines)
      throw ProtocolError(.failed, message.isEmpty ? "Update the server and check its Chromium dependencies." : message)
    }
    return Done()
  }
  router.on(ViewLiveBrowser.self) { request, caller in
    try await signedWindow(caller, request.key)
    if request.machine == background.machineID { return try await background.view(request.command, from: background.machineID) }
    guard let peer = await peers.client(for: request.machine) else { throw ProtocolError(.notFound, "Machine offline.") }
    return try await peer.call(RelayLiveBrowser(command: request.command), timeout: .seconds(10))
  }
  router.on(RelayLiveBrowser.self) { request, caller in
    guard case .tailnet = caller.origin, caller.hello.role == .server, caller.hello.machine.platform == .mac else {
      throw ProtocolError(.refused, "A live view needs a Mac server.")
    }
    return try await background.view(request.command, from: caller.hello.machine.id)
  }
  router.on(ListBrowserTabs.self) { _, caller in
    try ownWindow(caller)
    return try await browser.tabs()
  }
  router.on(SaveBrowserTab.self) { request, caller in
    try ownWindow(caller)
    return try await browser.save(request.tab)
  }
  router.on(CloseBrowserTab.self) { request, caller in
    try ownWindow(caller)
    try await browser.close(request.id)
    return Done()
  }
  router.on(ListBrowserCookies.self) { request, caller in
    try await signedWindow(caller, request.key)
    return try await browser.cookies()
  }
  router.on(SaveBrowserCookies.self) { request, caller in
    try await signedWindow(caller, request.key)
    return try await browser.save(request.changes)
  }
  router.on(ClearBrowserCookies.self) { request, caller in
    try await signedWindow(caller, request.key)
    try await browser.clear()
    return Done()
  }
}
