import Foundation
import Testing
@testable import WovenLibrary
import WovenProtocol

private func makeLibrary(_ name: String, folder: URL? = nil) async throws -> Library {
  let folder = folder ?? FileManager.default.temporaryDirectory.appendingPathComponent("woven-library-\(UUID().uuidString)")
  return try await Library.open(folder: folder, machineName: name)
}

private func sync(_ into: Library, from: Library) async throws {
  while true {
    let page = try await from.pull(after: try await into.cursor(for: from.machineID), limit: 50)
    try await into.apply(page, from: from.machineID)
    if !page.more { return }
  }
}

private func titles(_ library: Library, _ request: ListLibraryItems = ListLibraryItems(oldestFirst: true)) async throws -> [String] {
  try await library.libraryItems(request).items.map(\.title)
}

private let photo = Attachment(name: "screen.png", mimeType: "image/png", digest: "d1", size: 10)
private let report = Attachment(name: "report.pdf", mimeType: "application/pdf", digest: "d2", size: 20)

@Test func everyLibraryIndexesMessagesAsTheyAreSavedOrReceivedAndDropsThemWithTheirChat() async throws {
  let owner = try await makeLibrary("owner"), other = try await makeLibrary("other")
  let session = try await owner.createSession(runtime: .codex, title: "Research")
  _ = try await owner.appendItem(sessionID: session.id, content: .userMessage(
    text: "Read https://swift.org/blog please", attachments: [photo, report]))
  _ = try await owner.appendItem(sessionID: session.id, content: .assistantMessage(
    text: "Sources: [The Swift Blog](https://swift.org/blog) and [Docs](https://docs.swift.org)."))
  // Not between the person and their agents, or not a message.
  _ = try await owner.appendItem(sessionID: session.id, content: .userMessage(text: "See https://from.another/agent"),
                                 author: ItemAuthor(botID: "bot", name: "Helper"))
  _ = try await owner.appendItem(sessionID: session.id, content: .toolCall(ToolCall(
    name: "fetch", input: "https://tool.call/page", output: "https://tool.call/other")))

  let expected = ["screen.png", "report.pdf", "https://swift.org/blog", "The Swift Blog", "Docs"]
  #expect(try await titles(owner) == expected)
  try await sync(other, from: owner)
  #expect(try await titles(other) == expected)
  let items = try await other.libraryItems(ListLibraryItems(oldestFirst: true)).items
  #expect(items.map(\.kind) == [.image, .file, .link, .link, .link])
  #expect(items.map(\.fromPerson) == [true, true, true, false, false])
  #expect(items[0].attachment == photo && items[3].url == "https://swift.org/blog")

  try await owner.deleteSession(session.id)
  try await sync(other, from: owner)
  #expect(try await titles(owner).isEmpty)
  #expect(try await titles(other).isEmpty)
}

@Test func filesAnAgentHandsBackAreSentToThePersonByKind() async throws {
  let owner = try await makeLibrary("owner"), other = try await makeLibrary("other")
  let session = try await owner.createSession(runtime: .codex, title: "Report")
  _ = try await owner.appendItem(sessionID: session.id, content: .assistantMessage(
    text: "Here is the chart, as [the docs](https://swift.org/docs) describe.", attachments: [photo, report]))
  try await sync(other, from: owner)
  for library in [owner, other] {
    let items = try await library.libraryItems(ListLibraryItems(fromPerson: false, oldestFirst: true)).items
    #expect(items.map(\.title) == ["screen.png", "report.pdf", "the docs"])
    #expect(items.map(\.kind) == [.image, .file, .link] && items.allSatisfy { !$0.fromPerson })
    #expect(items.prefix(2).map(\.attachment) == [photo, report])
    #expect(try await library.libraryItems(ListLibraryItems(fromPerson: true)).items.isEmpty)
  }
}

@Test func aLibraryWithoutTheIndexBuildsItFromTheChatsItHolds() async throws {
  let folder = FileManager.default.temporaryDirectory.appendingPathComponent("woven-library-\(UUID().uuidString)")
  var library: Library? = try await makeLibrary("mac", folder: folder)
  let session = try await library!.createSession(runtime: .claudeCode, title: "Old chat")
  _ = try await library!.appendItem(sessionID: session.id, content: .userMessage(text: "https://swift.org", attachments: [report]))
  await library!.close()
  library = nil
  let file = try Connection(path: folder.appendingPathComponent("library.sqlite").path, readOnly: false)
  try file.execute("DROP TABLE library_items")

  let reopened = try await makeLibrary("mac", folder: folder)
  #expect(try await titles(reopened) == ["report.pdf", "https://swift.org"])
}

@Test func filtersCombineAcrossSenderPlaceAgentKindTimeAndWords() async throws {
  let mac = try await makeLibrary("mac")
  let work = try await mac.createFolder(name: "Work", path: "/work")
  let codex = try await mac.createSession(runtime: .codex, title: "In Work", folderID: work.id)
  let claude = try await mac.createSession(runtime: .claudeCode, title: "Loose")
  let bot = try await mac.createSession(runtime: .bots, title: "Bot chat")
  let long = Date().addingTimeInterval(-40 * 86_400)
  _ = try await mac.appendItem(sessionID: codex.id, content: .userMessage(text: "old https://old.org", attachments: [photo]),
                               createdAt: long)
  // Each a second apart, so the order is the order they were sent.
  _ = try await mac.appendItem(sessionID: codex.id, content: .assistantMessage(text: "[Swift](https://swift.org)"),
                               createdAt: Date().addingTimeInterval(-3))
  _ = try await mac.appendItem(sessionID: claude.id, content: .userMessage(text: "", attachments: [report]),
                               createdAt: Date().addingTimeInterval(-2))
  _ = try await mac.appendItem(sessionID: bot.id, content: .assistantMessage(text: "https://bots.dev"),
                               createdAt: Date().addingTimeInterval(-1))

  #expect(try await titles(mac, ListLibraryItems()) == ["https://bots.dev", "report.pdf", "Swift", "https://old.org", "screen.png"])
  #expect(try await titles(mac, ListLibraryItems(fromPerson: false)) == ["https://bots.dev", "Swift"])
  #expect(try await titles(mac, ListLibraryItems(places: [.bots])) == ["https://bots.dev"])
  #expect(try await titles(mac, ListLibraryItems(places: [LibraryPlace(projectID: "")])) == ["report.pdf"])
  #expect(try await titles(mac, ListLibraryItems(places: [LibraryPlace(projectID: work.projectID), .bots],
                                                 kinds: [.link], since: Date().addingTimeInterval(-86_400)))
          == ["https://bots.dev", "Swift"])
  #expect(try await titles(mac, ListLibraryItems(runtimes: [.codex, .claudeCode], kinds: [.image, .file])) == ["report.pdf", "screen.png"])
  #expect(try await titles(mac, ListLibraryItems(search: "work old")) == ["https://old.org"])
  let page = try await mac.libraryItems(ListLibraryItems(oldestFirst: true, offset: 1, limit: 2))
  #expect(page.items.map(\.title) == ["https://old.org", "Swift"] && page.more)
  #expect(Set(page.places) == [.bots, LibraryPlace(projectID: work.projectID),
                               LibraryPlace(projectID: "")])
  #expect(Set(page.runtimes) == [.codex, .claudeCode, .bots] && page.projects.map(\.name) == ["Work"])
}

@Test func onlyWebAddressesWrittenInProseAreLinks() {
  let message = """
    Here is [the guide](https://guide.dev/start "Start") and ![chart](https://img.dev/c.png), see also
    https://news.dev/story?id=1, (https://wiki.dev/Swift_(language)) and <https://auto.dev/x>.
    Cited as [[1]](https://paper.dev/a) and again [paper](https://paper.dev/a).

    ```swift
    let url = "https://code.dev/inside"
    ```
    Use `https://inline.dev/code` or file:///tmp/a.pdf, sandbox:/tmp/b.csv, /tmp/c.txt, www.plain.dev,
    mailto:me@mail.dev, http://localhost:3000, http://127.0.0.1:8080 and https://example.com/demo.

    [1]: https://source.dev/one
    [Second source]: <https://source.dev/two>
    [3]: https://source.dev/three "Third source"
    """
  #expect(LibraryLinks.links(in: message).map { "\($0.title) <\($0.url)>" } == [
    "the guide <https://guide.dev/start>",
    "chart <https://img.dev/c.png>",
    "https://news.dev/story?id=1 <https://news.dev/story?id=1>",
    "https://wiki.dev/Swift_(language) <https://wiki.dev/Swift_(language)>",
    "https://auto.dev/x <https://auto.dev/x>",
    "paper <https://paper.dev/a>",
    "https://source.dev/one <https://source.dev/one>",
    "Second source <https://source.dev/two>",
    "Third source <https://source.dev/three>",
  ])
}

@Test func sessionShowsTheLatestLinkedGitHubPullRequestAcrossMessagesAndMachines() async throws {
  let owner = try await makeLibrary("owner"), other = try await makeLibrary("other")
  let chat = try await owner.createSession(runtime: .codex, title: "Sidebar")
  let separate = try await owner.createSession(runtime: .codex, title: "Other")
  _ = try await owner.appendItem(sessionID: chat.id, content: .userMessage(
    text: "Issue #5 https://github.com/org/repo/issues/5 and `https://github.com/org/repo/pull/8`"))
  #expect(try await owner.session(chat.id)?.pullRequestNumber == nil)
  _ = try await owner.appendItem(sessionID: chat.id, content: .userMessage(
    text: "Review https://github.com/org/repo/pull/12#discussion_r123"))
  #expect(try await owner.session(chat.id)?.pullRequestNumber == 12)
  _ = try await owner.appendItem(sessionID: chat.id, content: .assistantMessage(
    text: "Updated [the PR](https://github.com/org/repo/pull/24/files?diff=split)"))
  _ = try await owner.appendItem(sessionID: chat.id, content: .userMessage(
    text: "Also https://github.com/org/repo/pull/30bad and https://github.com.evil.org/org/repo/pull/99"))
  _ = try await owner.appendItem(sessionID: chat.id, content: .assistantMessage(text: "Done"))
  try await sync(other, from: owner)
  for library in [owner, other] {
    let sessions = try await library.sessions()
    #expect(sessions.first { $0.id == chat.id }?.pullRequestNumber == 24)
    #expect(sessions.first { $0.id == separate.id }?.pullRequestNumber == nil)
  }
}
