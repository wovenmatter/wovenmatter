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
  edited[3].key = "changed"
  edited.remove(at: 2)
  try await secrets.setLocalModelServers(edited)
  var reports = before.map { row in
    JSONValue.object(["url": .string(row.server.url), "models": .array([.string("new")]),
                       "reasoning": .object(["new": .object(["efforts": .array([.string("high")])])])])
  }
  reports[1] = .null
  await #expect(throws: RuntimeError.self) { try await secrets.applyLocalCatalogs(reports, for: before) }
  let after = try await secrets.localModelServers()
  #expect(after.map(\.server.id) == ["updated", "unreachable", "rotated"])
  #expect(after[0].server.reportedReasoning?["new"]?.efforts == ["high"])
  #expect(after[0].server.contextWindow(of: "new") == 8192)
  #expect(after[1].server == before[1].server)
  #expect(after[2].key == "changed" && after[2].server.models == ["old"])
  await library.close()
}

@Test func newPiSessionsUseTheNewerSDKAndPreferTheBundleOnATie() throws {
  let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  defer { try? FileManager.default.removeItem(at: folder) }
  let agent = folder.appendingPathComponent("agent")
  let runtime = PiDurableRuntime(dataFolder: folder, agent: agent)
  func write(_ version: String, to root: URL) throws {
    let package = root.appendingPathComponent("node_modules/@earendil-works/pi-durable")
    try FileManager.default.createDirectory(at: package, withIntermediateDirectories: true)
    try Data("{\"version\":\"\(version)\"}".utf8).write(to: package.appendingPathComponent("package.json"))
  }
  let installed = runtime.data.appendingPathComponent("sdk/current")
  try write("1.9.0", to: agent)
  try write("1.10.0", to: installed)
  #expect(runtime.selectedSDK.root != nil && runtime.selectedSDK.version == "1.10.0")
  try write("1.10.0", to: agent)
  #expect(runtime.selectedSDK.root == nil)
  try write("1.10.0-beta.1", to: installed)
  #expect(runtime.selectedSDK.root == nil)
  try write("1.10.0+build", to: installed)
  #expect(runtime.selectedSDK.root == nil)
  try write("1.11.0", to: agent)
  #expect(runtime.selectedSDK.root == nil && runtime.selectedSDK.version == "1.11.0")
}
