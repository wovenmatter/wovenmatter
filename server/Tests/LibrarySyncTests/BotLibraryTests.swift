import Foundation
import Testing
@testable import WovenLibrary
import WovenProtocol

/// A library an earlier release wrote, with its Admin Bot marked in
/// `bots.kind`, opens with that column gone and its bots kept, and syncs
/// them to a library of this release.
@Test func anEarlierAdminBotColumnIsDroppedAndItsBotsKept() async throws {
  let folder = FileManager.default.temporaryDirectory.appendingPathComponent("woven-bots-\(UUID().uuidString)")
  defer { try? FileManager.default.removeItem(at: folder) }
  var library = try await Library.open(folder: folder, machineName: "a")
  try await library.saveBotMirror(BotMirror(
    bot: BotMirror.Bot(id: "b1", name: "Admin Bot", manager: false, managerID: nil, orchestrator: false, trashed: false,
                       createdAt: Date()),
    chats: [], items: [], checkpoint: "bot:b1", upTo: 0))
  await library.close()

  let path = folder.appendingPathComponent("library.sqlite").path
  do {
    let earlier = try Connection(path: path, readOnly: false)
    try earlier.execute("ALTER TABLE bots ADD COLUMN kind TEXT NOT NULL DEFAULT 'bot'; UPDATE bots SET kind = 'admin'")
  }

  library = try await Library.open(folder: folder, machineName: "a")
  let columns = try ReadOnlyDatabase(path: path).query("SELECT name FROM pragma_table_info('bots')").compactMap { $0.text("name") }
  #expect(!columns.isEmpty && !columns.contains("kind"))
  #expect(try await library.savedBots().bots.map(\.name) == ["Admin Bot"])

  let other = try await Library.open(
    folder: FileManager.default.temporaryDirectory.appendingPathComponent("woven-bots-\(UUID().uuidString)"), machineName: "b")
  while true {
    let page = try await library.pull(after: try await other.cursor(for: library.machineID), limit: 100)
    try await other.apply(page, from: library.machineID)
    if !page.more { break }
  }
  #expect(try await other.savedBots().bots.map(\.name) == ["Admin Bot"])
}
