import Foundation
import WovenLibrary
@testable import WovenServerKit
import Testing
import WovenProtocol

@Test func browserProfilesConvergeAfterSavingCookies() {
  let old = BrowserCookie(name: "sid", value: "old", domain: "example.test", path: "/", secure: true, httpOnly: true)
  var fresh = old
  fresh.value = "new"
  let key = old.key
  func updates(_ previous: BrowserCookie?, _ held: BrowserCookie?, _ observed: [BrowserCookie]?) ->
    (setting: [BrowserCookie], removing: [BrowserCookie.Key]) {
    BrowserSignIns.updates(previous: previous.map { [key: $0] } ?? [:], held: held.map { [key: $0] } ?? [:],
                           submitted: [key], observed: observed)
  }
  // A rotation must reach idle profiles without overwriting a later rotation
  // in the originating page while its save was in flight.
  #expect(updates(old, fresh, [fresh]).setting.isEmpty)
  #expect(updates(old, fresh, [old]).setting == [fresh])
  #expect(updates(old, fresh, nil).setting == [fresh])
  #expect(updates(nil, fresh, []).setting == [fresh])
  #expect(updates(old, nil, [old]).removing == [key])
  #expect(updates(old, nil, []).removing.isEmpty)
  // Rejected edits must also converge, even if the agreement did not change.
  #expect(updates(old, old, [fresh]).setting == [old])
  #expect(updates(old, old, []).setting == [old])
  #expect(updates(nil, nil, [fresh]).removing == [key])
}


@Test func backgroundCookieRecipientsFollowGrants() async throws {
  let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  defer { try? FileManager.default.removeItem(at: folder) }
  let library = try await Library.open(folder: folder, machineName: "Desktop")
  let secrets = try await Secrets.open(library: library, store: FileSecretStore(file: folder.appendingPathComponent("keys")))
  let store = BrowserStore(library: library, secrets: secrets)
  let desktop = library.machineID
  let host = UUID().uuidString.lowercased()
  try await library.put("machines", id: desktop, ["platform": .text("mac")])
  let publicKey = try #require(try await library.row("machines", id: desktop)?.values["public_key"])
  try await library.put("machines", id: host, ["name": .text("Background"), "platform": .text("linux"), "public_key": publicKey])
  func allow(_ machine: String, _ enabled: Bool, channel: String? = nil) async throws {
    try await store.grant(SetBackgroundAccess(key: "", machine: machine, channel: channel, enabled: enabled))
    await store.libraryChanged()
  }
  try await allow(desktop, true)
  #expect(try await store.allowed())
  #expect(try await !store.allowed(channel: "channel"))
  try await allow(desktop, true, channel: "channel")
  #expect(try await store.allowed(channel: "channel"))
  let cookie = BrowserCookie(name: "sid", value: "fixture", domain: "example.test", path: "/", secure: true, httpOnly: true)
  _ = try await store.save([BrowserCookieChange(key: cookie.key, cookie: cookie, was: nil)])
  func copies() async throws -> [SyncRow] {
    try await library.rows("browser_cookies", where: "machine_id", is: .text(host)).filter { $0.values["sealed"] != .null }
  }
  #expect(try await copies().isEmpty)
  try await allow(host, true)
  let copy = try #require(try await copies().first)
  guard case .blob(let sealed) = copy.values["sealed"] else { Issue.record("Missing sealed copy"); return }
  #expect(sealed.range(of: Data(cookie.value.utf8)) == nil)
  try await allow(host, false)
  #expect(try await copies().isEmpty)
  try await library.put("browser_cookies", id: copy.id, ["sealed": .blob(sealed)])
  await store.libraryChanged()
  #expect(try await copies().isEmpty)
  #expect(try await store.cookies() == [cookie])
  try await allow(host, true)
  #expect(try await copies().count == 1)
  try await library.removeMachine(host)
  #expect(try await copies().isEmpty)
  await library.close()
}
