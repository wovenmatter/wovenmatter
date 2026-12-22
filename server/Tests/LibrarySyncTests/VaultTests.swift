import Foundation
import Testing
import WovenLibrary
import WovenProtocol

@Test func vaultStoresOriginalsAndSearchesFileMetadata() async throws {
  let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  let library = try await Library.open(folder: folder, machineName: "Mac")
  defer { Task { await library.close(); try? FileManager.default.removeItem(at: folder) } }
  let bytes = Data([0, 1, 2, 3, 255])
  let image = Attachment(name: "Screenshot Café.png", mimeType: "image/png", digest: Library.digest(of: bytes),
                         size: Int64(bytes.count))
  let capture = SaveToVault(attachment: image)
  await #expect(throws: LibraryError.self) { try await library.saveToVault(capture) }
  _ = try await library.storeContent(bytes)
  var invalid = image
  invalid.name = "../some/path"
  let badName = SaveToVault(attachment: invalid)
  await #expect(throws: LibraryError.self) { try await library.saveToVault(badName) }
  invalid = image
  invalid.size += 1
  let wrongSize = SaveToVault(attachment: invalid)
  await #expect(throws: LibraryError.self) { try await library.saveToVault(wrongSize) }
  try await library.saveToVault(SaveToVault(url: "https://swift.org"))
  try await library.saveToVault(capture)
  let items = try await library.searchVault(SearchVault(query: "cafe SCREEN image")).items
  let item = try #require(items.first)
  #expect(items.count == 1 && item.attachment == image && item.url.isEmpty)
  try await library.editVaultItem(EditVaultItem(id: item.id, title: "Pricing", note: "Compare"))
  // An older queued share can arrive after a more recent save.
  let repeatImage = SaveToVault(attachment: image, savedAt: .init(timeIntervalSince1970: 1))
  try await library.saveToVault(repeatImage)
  let pdf = Attachment(name: "Report.pdf", mimeType: "application/pdf",
                       digest: try await library.storeContent(Data("PDF".utf8)), size: 3)
  try await library.saveToVault(SaveToVault(attachment: pdf))
  #expect(try await library.searchVault(SearchVault()).items.count == 3)
  #expect(try await library.searchVault(SearchVault(query: "pricing png compare")).items.first?.id == item.id)
  #expect(try await library.searchVault(SearchVault(query: "file")).items.count == 2)
  #expect(try await library.content(image.digest)?.data == bytes)
  let files = try await library.vaultFiles(after: 0)
  #expect(files.map(\.digest) == [image.digest, pdf.digest])
  #expect(try await library.vaultFiles(after: files[0].changed).map(\.digest) == [pdf.digest])
  try await library.deleteVaultItem(item.id)
  try await library.saveToVault(capture)
  try await library.saveToVault(repeatImage)
  #expect(try await library.searchVault(SearchVault(query: "image")).items.isEmpty)
  #expect(try await library.vaultFiles(after: 0).map(\.digest) == [pdf.digest])
}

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
  let repeatLink = SaveToVault(url: first.url, title: "Other title")
  try await library.saveToVault(repeatLink)
  #expect(try await library.searchVault(SearchVault()).items.map(\.id).first == id)
  #expect(try await library.searchVault(SearchVault(query: "cafe READER price")).items.isEmpty)
  #expect(try await library.searchVault(SearchVault(query: "cafe READER 25% pricing")).items.map(\.id) == [id])
  try await library.deleteVaultItem(id)
  try await library.saveToVault(first)
  // The app may restart after a duplicate share was merged but before the
  // inbox file was removed. Neither retry may undo the person's deletion.
  try await library.saveToVault(repeatLink)
  await #expect(throws: LibraryError.self) { try await library.editVaultItem(edit) }
  #expect(try await library.searchVault(SearchVault()).items.map(\.title) == ["Other"])
  try await library.saveToVault(SaveToVault(url: first.url))
  #expect(try await library.searchVault(SearchVault()).items.count == 2)
}
