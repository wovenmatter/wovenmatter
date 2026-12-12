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
/// every machine as a sealed secret is, and only this machine's own UI reads
/// them, opened, while sign-in sync is on.
actor BrowserStore {
  private let library: Library
  private let secrets: Secrets
  /// Cookies opened from this machine's rows, by row id, with the stamp each was opened at.
  private var opened: [String: (stamp: String, cookie: BrowserCookie)] = [:]
  /// The key that names cookie rows, with the stamp of the row it came from.
  private var nameKey: (stamp: String, key: SymmetricKey)?
  /// The machines that have been given a copy of every cookie this one holds.
  private var sealedFor: Set<String> = []

  init(library: Library, secrets: Secrets) {
    self.library = library
    self.secrets = secrets
  }

  private var machineID: String { library.machineID }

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
    if current == nil {
      values["session_id"] = tab.sessionID.map(SQLValue.text) ?? .null
      values["opened_at"] = .integer(tab.openedAt)
    }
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

  /// The cookies sealed for this machine, opened: none while sync is off,
  /// and never a loopback or expired one. A cookie also held under another
  /// key's name (two machines once made a key at the same time) is kept
  /// under this key's name only.
  func cookies() async throws -> [BrowserCookie] {
    guard await enabled() else { return [] }
    let key = try await nameKey()
    let now = Date().timeIntervalSince1970
    var kept: [BrowserCookie.Key: (name: String, stamp: String, cookie: BrowserCookie)] = [:]
    var rename: [(name: String, cookie: BrowserCookie)] = []
    var clear: Set<String> = []
    var seen: Set<String> = []
    for row in try await library.rows("browser_cookies", where: "machine_id", is: .text(machineID)) {
      guard case .text(let name)? = row.values["name"], name != Self.keyName,
            case .blob(let sealed)? = row.values["sealed"] else { continue }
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
      if cookie.isLoopback || (cookie.expires.map { $0 < now } ?? false) { clear.insert(name); continue }
      let expected = Self.rowName(cookie.key, key: key)
      if name != expected {
        clear.insert(name)
        // Only if nothing newer was written under this key's name.
        let current = try await library.row("browser_cookies", id: "\(expected):\(machineID)")
        if current.map({ $0.stamp < row.stamp }) ?? true { rename.append((expected, cookie)) }
        continue
      }
      kept[cookie.key] = (name, row.stamp, cookie)
    }
    opened = opened.filter { seen.contains($0.key) }
    if !clear.isEmpty || !rename.isEmpty {
      try await write(cookies: rename, clearing: clear)
      for (name, cookie) in rename { kept[cookie.key] = (name, "", cookie) }
    }
    return kept.values.map(\.cookie).filter { !$0.isLoopback }
  }

  /// Seals what the browser set and clears what it removed, for every
  /// machine, in one write. Loopback cookies, and everything while sync is
  /// off, are left out.
  func save(set: [BrowserCookie], removed: [BrowserCookie.Key]) async throws {
    guard set.count + removed.count <= SaveBrowserCookies.limit else {
      throw ProtocolError(.badRequest, "Send at most \(SaveBrowserCookies.limit) cookies at once.")
    }
    guard await enabled() else { return }
    let key = try await nameKey()
    let valid = set.filter { cookie in
      !cookie.isLoopback && !cookie.domain.isEmpty && cookie.domain.utf8.count <= 255 && cookie.path.utf8.count <= 1024
        && cookie.name.utf8.count + cookie.value.utf8.count <= 8192
    }
    let removing = removed.filter { !isLoopbackHost($0.domain.hasPrefix(".") ? String($0.domain.dropFirst()) : $0.domain) }
    try await write(cookies: valid.map { (Self.rowName($0.key, key: key), $0) },
                    clearing: Set(removing.map { Self.rowName($0, key: key) }))
  }

  /// Clears every shared sign-in on every machine. The naming key stays.
  func clear() async throws {
    var names: Set<String> = []
    for row in try await library.rows("browser_cookies") {
      if case .text(let name)? = row.values["name"], name != Self.keyName, row.values["sealed"] != .null { names.insert(name) }
    }
    try await write(cookies: [], clearing: names)
  }

  /// Gives each machine that has never had a copy of a cookie this one holds
  /// its copy: a machine that joined since, say. A row emptied by a removal
  /// stays empty. Runs only when the machines that can be sealed for change.
  func sealForEveryMachine() async {
    guard let machines = try? await secrets.sealableMachines(), machines != sealedFor else { return }
    defer { sealedFor = machines }
    guard let rows = try? await library.rows("browser_cookies", where: "machine_id", is: .text(machineID)) else { return }
    var writes: [(id: String, values: [String: SQLValue])] = []
    for row in rows {
      guard case .text(let name)? = row.values["name"], case .blob(let sealed)? = row.values["sealed"],
            let value = try? await secrets.open(sealed, name: Self.sealName(name)) else { continue }
      var missing: Set<String> = []
      for machine in machines where (try? await library.row("browser_cookies", id: "\(name):\(machine)")) ?? nil == nil {
        missing.insert(machine)
      }
      guard !missing.isEmpty, let copies = try? await secrets.seal(value, name: Self.sealName(name), for: missing) else { continue }
      writes += copies.map { ("\(name):\($0.key)", ["name": .text(name), "machine_id": .text($0.key), "sealed": .blob($0.value)]) }
    }
    if !writes.isEmpty { try? await library.put("browser_cookies", rows: writes) }
  }

  // MARK: Rows

  /// The row that holds the key cookie rows are named with.
  private static let keyName = "key"

  /// What a sealed value is bound to, so it opens only as its own row.
  private static func sealName(_ name: String) -> String { "browser-cookie:" + name }

  /// A cookie's row name: its domain, path and name, digested with the key.
  private static func rowName(_ key: BrowserCookie.Key, key nameKey: SymmetricKey) -> String {
    let identity = Data([key.domain.lowercased(), key.path, key.name].joined(separator: "\u{0}").utf8)
    return HMAC<SHA256>.authenticationCode(for: identity, using: nameKey).map { String(format: "%02x", $0) }.joined()
  }

  /// The key cookie rows are named with, made and sealed for every machine
  /// the first time.
  private func nameKey() async throws -> SymmetricKey {
    let row = try await library.row("browser_cookies", id: "\(Self.keyName):\(machineID)")
    if let row, let cached = nameKey, cached.stamp == row.stamp { return cached.key }
    if let row, case .blob(let sealed)? = row.values["sealed"] {
      let key = SymmetricKey(data: try await secrets.open(sealed, name: Self.sealName(Self.keyName)))
      nameKey = (row.stamp, key)
      return key
    }
    let key = SymmetricKey(size: .bits256)
    try await write([(Self.keyName, key.withUnsafeBytes { Data($0) })], clearing: [])
    if let row = try await library.row("browser_cookies", id: "\(Self.keyName):\(machineID)") { nameKey = (row.stamp, key) }
    return key
  }

  private func write(cookies: [(name: String, cookie: BrowserCookie)], clearing: Set<String>) async throws {
    try await write(try cookies.map { ($0.name, try JSONEncoder().encode($0.cookie)) }, clearing: clearing)
  }

  /// Seals each value under its name for every machine, and clears each
  /// name in `clearing` for every machine that has a row of it.
  private func write(_ values: [(name: String, value: Data)], clearing: Set<String>) async throws {
    let machines = try await secrets.sealableMachines()
    var rows: [(id: String, values: [String: SQLValue])] = []
    for (name, value) in values {
      for (machine, sealed) in try await secrets.seal(value, name: Self.sealName(name), for: machines) {
        rows.append(("\(name):\(machine)", ["name": .text(name), "machine_id": .text(machine), "sealed": .blob(sealed)]))
      }
    }
    let writing = Set(values.map(\.name))
    var deleting: [String] = []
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

func registerBrowser(_ router: inout Router, browser: BrowserStore) {
  /// Only this Mac's own window reads or writes its browser's tabs and sign-ins.
  @Sendable func ownWindow(_ caller: Caller) throws {
    guard case .local = caller.origin, caller.hello.role == .ui else {
      throw ProtocolError(.refused, "Only this machine's own window uses its browser.")
    }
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
  router.on(ListBrowserCookies.self) { _, caller in
    try ownWindow(caller)
    return try await browser.cookies()
  }
  router.on(SaveBrowserCookies.self) { request, caller in
    try ownWindow(caller)
    try await browser.save(set: request.set, removed: request.removed)
    return Done()
  }
  router.on(ClearBrowserCookies.self) { _, caller in
    try ownWindow(caller)
    try await browser.clear()
    return Done()
  }
}
