import Foundation
import Testing
import WovenLibrary
import WovenProtocol
@testable import WovenServerKit

@Test func browserTabsReleaseOnlyPermanentlyDeletedOwners() async throws {
  let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  defer { try? FileManager.default.removeItem(at: folder) }
  let library = try await Library.open(folder: folder, machineName: "Desktop")
  let secrets = try await Secrets.open(library: library, store: FileSecretStore(file: folder.appendingPathComponent("keys")))
  let store = BrowserStore(library: library, secrets: secrets)
  let main = BrowserTab.channelOwner("news", thread: nil)
  let thread = BrowserTab.channelOwner("news", thread: 7)
  let owners = ["chat", main, thread, BrowserTab.outsideOwner]
  for (index, owner) in owners.enumerated() {
    _ = try await store.save(BrowserTab(id: String(index), url: "https://example.test/", title: "Test",
                                        machineID: library.machineID, sessionID: owner, openedAt: Int64(index)))
  }
  // The tab came first. Neither missing rows nor Trash authorize a release.
  try await library.put("sessions", id: "chat", ["archived": .integer(1)])
  try await library.put("channels", id: "news", ["trashed": .integer(1)])
  try await library.put("sessions", id: BrowserTab.outsideOwner, [:])
  try await library.delete("sessions", id: BrowserTab.outsideOwner)
  #expect(try await store.tabs().compactMap(\.sessionID) == owners)
  var page = try #require(try await store.tabs().first)
  try await library.delete("sessions", id: "chat")
  #expect(try await store.tabs().map(\.sessionID) == [nil, main, thread, BrowserTab.outsideOwner])
  #expect(try await store.save(page).sessionID == nil)
  page.sessionID = "another"
  #expect(try await store.save(page) == page)

  // Even an unsaved thread can own a tab. A channel move deletes only the host's session.
  try await library.put("sessions", id: "channel:host:news:7", [:])
  try await library.delete("sessions", id: "channel:host:news:7")
  #expect(try await store.tabs().map(\.sessionID) == ["another", main, thread, BrowserTab.outsideOwner])
  try await library.put("deleted_channel_threads", id: "news:7", ["deleted_at": .integer(1)])
  #expect(try await store.tabs().map(\.sessionID) == ["another", main, nil, BrowserTab.outsideOwner])
  try await store.close("2")
  try await library.purgeChannel("news")
  #expect(try await store.tabs().map(\.sessionID) == ["another", nil, BrowserTab.outsideOwner])
  await library.close()
}

@Test func browserTabsReleaseDeletedOwnersOnUpgradeAndLateSync() async throws {
  let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  defer { try? FileManager.default.removeItem(at: folder) }
  let old = try await Library.open(folder: folder, machineName: "Desktop")
  try await old.put("sessions", id: "gone", [:])
  try await old.delete("sessions", id: "gone")
  try await old.put("browser_tabs", id: "tab", ["machine_id": .text(old.machineID)])
  let cursor = try await old.pull(after: 0).next
  await old.close()
  try SQLiteFixture(old.fileURL).execute("UPDATE browser_tabs SET session_id = 'gone'")
  let library = try await Library.open(folder: folder, machineName: "Desktop")
  let changes = try await library.pull(after: cursor).rows
  #expect(changes.map(\.table) == ["browser_tabs"])
  var late = try #require(changes.first)
  #expect(late.values["session_id"] == .null)
  late.id = "late"
  late.values["session_id"] = .text("gone")
  try await library.apply(SyncPage(rows: [late], next: 1, more: false), from: "peer")
  let repaired = try #require(try await library.row("browser_tabs", id: late.id))
  #expect(repaired.values["session_id"] == .null && repaired.stamp > late.stamp)
  await library.close()
}
