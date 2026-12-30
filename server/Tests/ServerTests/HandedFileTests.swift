import Foundation
import Testing
import WovenLibrary
import WovenProtocol
@testable import WovenServerKit

private func server(tailnet: StandInTailnet) async throws -> (server: WovenServer, socket: String) {
  let folder = FileManager.default.temporaryDirectory.appendingPathComponent("woven-server-\(UUID().uuidString)")
  let socket = "/tmp/wvt-\(UUID().uuidString.prefix(8)).sock"
  var options = WovenServer.Options(
    dataFolder: folder, socketPath: socket, listen: ("127.0.0.1", 0), appVersion: "test", machineName: "test",
    tailnet: tailnet, runtimes: [StandInRuntime()], discoveryInterval: .seconds(3600))
  options.secretStore = FileSecretStore(file: folder.appendingPathComponent("secrets.json"))
  return (try await WovenServer.start(options), socket)
}

private func connect(_ socket: String) async throws -> Client {
  let client = Client(transport: try await connectWebSocket(.unix(path: socket)))
  _ = try await client.open(Hello(role: .ui, machine: Machine(id: "ui", name: "UI"), appVersion: "test"))
  return client
}

/// A file an agent hands back is one attachment on its message, saved once
/// where the call came, in the person's Library as sent by the agent, and
/// fetched by digest on a machine that does not hold it.
@Test(.timeLimit(.minutes(1)))
func aFileAnAgentHandsBackIsSavedOnceOnItsMessageAndFetchedOnAnotherMachine() async throws {
  let tailnetA = StandInTailnet(), tailnetB = StandInTailnet()
  let a = try await server(tailnet: tailnetA), b = try await server(tailnet: tailnetB)
  defer { a.server.stopLater(); b.server.stopLater() }
  tailnetA.setMachines([TailnetMachine(name: "b", host: "127.0.0.1", port: b.server.port!)])
  tailnetB.setMachines([TailnetMachine(name: "a", host: "127.0.0.1", port: a.server.port!)])
  await a.server.discoverMachines()
  await b.server.discoverMachines()
  let onA = try await connect(a.socket), onB = try await connect(b.socket)
  let session = try await onA.call(CreateSession(runtime: StandInRuntime.kind, title: "Report"))

  let pdf = Data("%PDF-1.7\n".utf8) + Data(repeating: 0x20, count: 4096)
  let file = FileManager.default.temporaryDirectory.appendingPathComponent("woven-\(UUID().uuidString)-report.pdf")
  try pdf.write(to: file)
  defer { try? FileManager.default.removeItem(at: file) }
  let arguments = String(decoding: try Wire.encoder.encode(JSONValue.object([
    "path": .string(file.path), "name": .string("Q3 report.pdf"), "caption": .string("The quarter's numbers"),
  ])), as: UTF8.self)
  let subscription = try await onA.subscribe(SubscribeSession(sessionID: session.id))
  _ = try await onA.call(SendTurn(sessionID: session.id, text: "woven send_file \(arguments)"))
  var live: [SessionItem] = []
  for try await event in subscription.events {
    if case .itemFinished(let item) = event { live.append(item) }
    if event == .runState(.idle) { break }
  }

  let items = try await onA.call(SessionItems(sessionID: session.id))
  #expect(items == live)
  let attachment = Attachment(name: "Q3 report.pdf", mimeType: "application/pdf", digest: Library.digest(of: pdf),
                              size: Int64(pdf.count))
  #expect(items.map(\.content).filter {
    if case .assistantMessage = $0 { true } else { false }
  } == [.assistantMessage(text: "The quarter's numbers", attachments: [attachment])])
  #expect(try await a.server.library.content(attachment.digest)?.data == pdf)

  // It is in the Library as a file the agent sent. A path in a message's text is never a Library
  // file, in any form; a web link still is a link.
  _ = try await onA.call(SendTurn(sessionID: session.id, text: """
    Saved to /tmp/report.pdf and [the chart](file:///tmp/chart.png), sandbox:/mnt/data/out.csv,
    MEDIA: /tmp/clip.mp4. Source: https://reports.acme.dev/q3.pdf
    """))
  var library: [LibraryItem] = []
  // The person's message and the stand-in's echo of it.
  for _ in 0..<200 where library.count < 3 {
    library = try await a.server.library.libraryItems(ListLibraryItems(oldestFirst: true)).items
      .filter { $0.sessionID == session.id }
    try await Task.sleep(for: .milliseconds(25))
  }
  #expect(library.map(\.attachment) == [attachment, nil, nil])
  #expect(library.first?.fromPerson == false && library.first?.kind == .file)
  #expect(library.map { $0.url ?? $0.attachment?.name } == ["Q3 report.pdf", "https://reports.acme.dev/q3.pdf",
                                                         "https://reports.acme.dev/q3.pdf"])

  // B has the message by sync, and its UI fetches the file through B.
  var copied: [SessionItem] = []
  for _ in 0..<200 where !copied.starts(with: items) {
    copied = try await onB.call(SessionItems(sessionID: session.id))
    try await Task.sleep(for: .milliseconds(25))
  }
  #expect(copied.starts(with: items))
  #expect(try await b.server.library.hasContent(attachment.digest) == false)
  #expect(try await onB.call(FetchContent(digest: attachment.digest)).data == pdf)
}

/// Only one regular file the agent can read, of at most 25 MiB, with a name
/// that is one path component; a channel's comes from its own files, never this
/// machine's disk.
@Test
func onlyAFileTheAgentCanReadAndOfAtMost25MiBIsHandedBack() throws {
  let folder = FileManager.default.temporaryDirectory.appendingPathComponent("woven-handed-\(UUID().uuidString)")
  try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
  defer { try? FileManager.default.removeItem(at: folder) }
  let png = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]) + Data(repeating: 7, count: 24)
  let shot = folder.appendingPathComponent("capture.bin")
  try png.write(to: shot)
  let large = folder.appendingPathComponent("large.zip")
  FileManager.default.createFile(atPath: large.path, contents: nil)
  let handle = try FileHandle(forWritingTo: large)
  try handle.truncate(atOffset: UInt64(HandedFiles.limit + 1))
  try handle.close()

  func handed(_ fields: [String: JSONValue], channel: ChannelFile? = nil, fromChannel: Bool = false) -> String {
    do {
      let file = try HandedFiles.file(Arguments(value: .object(fields)), channelFile: channel, fromChannel: fromChannel)
      return "\(file.name) \(file.mimeType) \(file.data.count)"
    } catch { return "\(error)" }
  }
  // An image is known by its bytes, whatever its name says.
  #expect(handed(["path": .string(shot.path), "name": .string("a/b:shot.png")]) == "a_b:shot.png image/png \(png.count)")
  #expect(handed(["path": .string(large.path)]).contains("at most 25 MB"))
  #expect(handed(["path": .string(folder.path)]).contains("is not a file"))
  #expect(handed(["path": .string("capture.bin")]).contains("absolute"))
  #expect(handed(["path": .string(shot.path + ".gone")]).hasPrefix("There is no file"))
  #expect(handed([:]) == "Give `path`.")
  // A channel's file is the bytes its runtime read at the path it gave; this machine's disk is never read for it.
  #expect(handed(["path": .string("/workspace/out.csv")], channel: ChannelFile(path: "/workspace/out.csv", data: Data("a,b\n".utf8)),
                 fromChannel: true) == "out.csv text/csv 4")
  #expect(handed(["path": .string(shot.path)], fromChannel: true).contains("could not be read from your files"))
  #expect(handed(["path": .string(shot.path)], channel: ChannelFile(path: "/workspace/other", data: png), fromChannel: true)
    .contains("could not be read from your files"))
}

/// A channel's file reaches its runtime with the call's result, to be shown in
/// its own chat; a caller in no chat is refused.
@Test(.timeLimit(.minutes(1)))
func aChannelsHandedFileComesBackWithTheResultAndACallerInNoChatIsRefused() async throws {
  let machine = try await server(tailnet: StandInTailnet())
  defer { machine.server.stopLater() }
  let tools = try #require(await machine.server.channels.toolsForTests)
  let offered: [String] = tools.listing(forChannels: true).compactMap { $0["name"]?.string }
  #expect(offered.contains("send_file"))

  let csv = Data("month,total\nOct,12\n".utf8)
  let channel = ToolCaller(machineID: machine.server.machineID, channelID: "b1", channelConversation: ChannelConversation(id: 1))
  let result = await tools.call("send_file", arguments: .object(["path": .string("/workspace/sales.csv"), "caption": .string("Sales")]),
                                caller: channel, channelFile: ChannelFile(path: "/workspace/sales.csv", data: csv))
  #expect(!result.isError)
  #expect(result.structuredContent?["sentIn"]?.string == "chat")
  let attachment = try #require(try result.meta?["wovenAttachment"]?.decode(Attachment.self))
  #expect(attachment == Attachment(name: "sales.csv", mimeType: "text/csv", digest: Library.digest(of: csv), size: Int64(csv.count)))
  #expect(result.meta?["wovenCaption"]?.string == "Sales")
  #expect(try await machine.server.library.content(attachment.digest)?.data == csv)

  let outside = ToolCaller(machineID: machine.server.machineID)
  #expect(await tools.call("send_file", arguments: .object(["path": .string("/etc/hosts")]), caller: outside).isError)
}
