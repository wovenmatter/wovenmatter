import Foundation
import Testing
import WovenLibrary
import WovenProtocol
@testable import WovenServerKit

@Test func backgroundCatalogRefreshPreservesEditsAndRepairsOlderCatalogs() async throws {
  let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  defer { try? FileManager.default.removeItem(at: folder) }
  let library = try await Library.open(folder: folder, machineName: "Host")
  let secrets = try await Secrets.open(library: library, store: FileSecretStore(file: folder.appendingPathComponent("secrets.json")))
  func saved(_ id: String) -> Secrets.SavedModelServer {
    .init(server: LocalModelServer(id: id, url: "http://localhost/" + id, models: ["old"], verifiedAt: Date()), key: "local")
  }
  let before = [saved("updated"), saved("unreachable"), saved("removed"), saved("rotated")]
  var edited = before
  edited[0].server.contextWindows = ["new": 8192]
  edited[0].server.maxOutputTokens = ["new": 2048]
  edited[3].key = "changed"
  edited.remove(at: 2)
  let entries = edited
  try await secrets.updateLocalModelServers { $0 = entries }
  var reports = before.map { row in
    JSONValue.object(["url": .string(row.server.url), "models": .array([.string("new")]),
                       "maxOutputTokens": .object(["new": .integer(4096)]),
                       "reasoning": .object(["new": .object(["efforts": .array([.string("high")])])])])
  }
  reports[1] = .null
  await #expect(throws: RuntimeError.self) { try await secrets.applyLocalCatalogs(reports, for: before) }
  let after = try await secrets.localModelServers()
  #expect(after.map(\.server.id) == ["updated", "unreachable", "rotated"])
  #expect(after[0].server.reportedReasoning?["new"]?.efforts == ["high"])
  #expect(after[0].server.limit(.contextWindow, of: "new").tokens == 8192)
  #expect(after[0].server.limit(.maxOutputTokens, of: "new").reported == 4096)
  #expect(after[0].server.limit(.maxOutputTokens, of: "new").tokens == 2048)
  #expect(after[1].server == before[1].server)
  #expect(after[2].key == "changed" && after[2].server.models == ["old"])
  await library.close()
}
