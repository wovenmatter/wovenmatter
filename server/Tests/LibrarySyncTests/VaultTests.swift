import Foundation
import Testing
import WovenLibrary
import WovenProtocol

@Test func vaultSearchAndShareRetriesKeepThePersonsNotes() async throws {
  let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  let library = try await Library.open(folder: folder, machineName: "Mac")
  defer { Task { await library.close(); try? FileManager.default.removeItem(at: folder) } }
  for bad in ["file:///private/data", "javascript:alert(1)", "http://", "https://a@b", "not a link"] {
    await #expect(throws: LibraryError.self) { try await library.saveToVault(SaveToVault(url: bad)) }
  }
  let first = SaveToVault(url: "https://x.com/reader/status/123?x=25%25", title: "Café", savedAt: .init(timeIntervalSince1970: 5))
  try await library.saveToVault(first)
  try await library.saveToVault(SaveToVault(url: "https://youtu.be/watch", title: "Other", savedAt: .init(timeIntervalSince1970: 6)))
  let page = try await library.searchVault(SearchVault(limit: 1))
  #expect(page.more && page.items.map(\.title) == ["Other"])
  #expect(try await library.searchVault(SearchVault(query: "YouTube")).items.map(\.title) == ["Other"])
  #expect(try await library.searchVault(SearchVault(query: "Tweet reader")).items.map(\.url) == [first.url])
  let next = try await library.searchVault(SearchVault(offset: 1, limit: 1))
  #expect(!next.more && next.items.map(\.title) == ["Café"])
  let id = try #require(next.items.first?.id)
  let edit = EditVaultItem(id: id, title: "Café", note: "Look into pricing")
  try await library.editVaultItem(edit)
  try await library.saveToVault(first)
  try await library.saveToVault(SaveToVault(url: first.url, title: "Other title"))
  #expect(try await library.searchVault(SearchVault()).items.map(\.id).first == id)
  #expect(try await library.searchVault(SearchVault(query: "cafe READER price")).items.isEmpty)
  #expect(try await library.searchVault(SearchVault(query: "cafe READER 25% pricing")).items.map(\.id) == [id])
  try await library.deleteVaultItem(id)
  try await library.saveToVault(first)
  await #expect(throws: LibraryError.self) { try await library.editVaultItem(edit) }
  #expect(try await library.searchVault(SearchVault()).items.map(\.title) == ["Other"])
  try await library.saveToVault(SaveToVault(url: first.url))
  #expect(try await library.searchVault(SearchVault()).items.count == 2)
}
