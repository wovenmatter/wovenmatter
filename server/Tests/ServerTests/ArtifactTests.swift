import Foundation
import Testing
import WovenProtocol
@testable import WovenServerKit

@Test(.timeLimit(.minutes(1)))
func noteWrittenByTwoWritersOnOneServerKeepsTheNewerAndTheOtherInHistory() async throws {
  let folder = FileManager.default.temporaryDirectory.appendingPathComponent("woven-server-\(UUID().uuidString)")
  let socket = "/tmp/wvt-\(UUID().uuidString.prefix(8)).sock"
  var options = WovenServer.Options(dataFolder: folder, socketPath: socket, listen: nil, appVersion: "test",
                                    machineName: "test", tailnet: StandInTailnet(), runtimes: [StandInRuntime()])
  options.secretStore = FileSecretStore(file: folder.appendingPathComponent("secrets.json"))
  let server = try await WovenServer.start(options)
  defer { server.stopLater() }
  func connect() async throws -> Client {
    let client = Client(transport: try await connectWebSocket(.unix(path: socket)))
    _ = try await client.open(Hello(role: .ui, machine: Machine(id: "ui", name: "UI"), appVersion: "test"))
    return client
  }
  func note(_ text: String) throws -> String {
    try NoteDocument(blocks: [.richText(NoteRichTextBlock(runs: [NoteTextRun(text: text)]))]).encoded()
  }
  let editor = try await connect(), agent = try await connect()

  let created = try await editor.call(CreateArtifact(kind: .note, title: "Plan"))
  let base = created.artifact.stamp
  // The agent edits on top of what it read; the editor, still on the same base, writes after it.
  let agentWrite = try await agent.call(WriteArtifact(artifactID: created.artifact.id, basedOn: base, body: note("agent")))
  #expect(!agentWrite.replacedUnseen)
  let editorWrite = try await editor.call(WriteArtifact(artifactID: created.artifact.id, basedOn: base, body: note("person")))
  #expect(editorWrite.replacedUnseen)

  let current = try await agent.call(ReadArtifact(artifactID: created.artifact.id))
  #expect(NoteDocument.decode(current.body).plainText == "person")
  let versions = try await agent.call(ListArtifactVersions(artifactID: created.artifact.id))
  #expect(versions.map(\.reason) == [.conflict])
  let kept = try await agent.call(ReadArtifactVersion(versionID: try #require(versions.first).id))
  #expect(NoteDocument.decode(kept.body).plainText == "agent")
}

@Test func aNoteEncodedBlockByBlockIsByteForByteTheWholeEncoding() throws {
  let list = NoteListFormatting(levels: [NoteTextList(markerFormat: "{decimal}.")], headIndent: 28, firstLineHeadIndent: 6)
  var document = NoteDocument(kind: .note, blocks: [
    .richText(NoteRichTextBlock(style: .heading1, text: "Plan / goals")),
    .richText(NoteRichTextBlock(style: .numberedList, runs: [NoteTextRun(text: "One "), NoteTextRun(text: "bold", bold: true)], list: list)),
    .richText(NoteRichTextBlock(style: .numberedList, text: "Two \"quoted\" é", list: list)),
    .table(NoteTableBlock(rows: 2, columns: 2, headerRow: true)),
    .richText(NoteRichTextBlock(text: "")),
  ])
  let encoder = NoteDocumentEncoder()
  #expect(try encoder.encode(document) == document.encoded())
  // Edit one block, add one, remove one: still identical to a full encoding.
  guard case .richText(var second) = document.blocks[2] else { Issue.record("not text"); return }
  second.runs.append(NoteTextRun(text: " more", italic: true))
  document.blocks[2] = .richText(second)
  document.blocks.insert(.richText(NoteRichTextBlock(style: .bulletedList, text: "new")), at: 1)
  document.blocks.remove(at: 4)
  #expect(try encoder.encode(document) == document.encoded())
  document.databaseLink = nil
  document.html = "<p>kept</p>"
  #expect(try encoder.encode(document) == document.encoded())

  let page = NoteDocument(kind: .canvas, blocks: [.richText(NoteRichTextBlock(id: "a", text: "Task"))],
                          boardItems: ["a": BoardItem(task: BoardTask())])
  #expect(try encoder.encode(page) == page.encoded())
  var app = NoteDocument(kind: .html, html: "<b>x</b>")
  app.artifactState = [:]
  #expect(try encoder.encode(app) == app.encoded())
}
