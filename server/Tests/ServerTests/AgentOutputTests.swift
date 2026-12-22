import Foundation
import Testing
import WovenLibrary
import WovenProtocol
@testable import WovenServerCore
@testable import WovenServerKit

@Test func linesAreTheSameHoweverTheWritesAreCut() {
  let text = "first\n\n日本語 🧵 \"x\"\r\n" + String(repeating: "long ", count: 200) + "\nlast, unfinished"
  let bytes = Data(text.utf8)
  // By scalars, since "\r\n" is one Character.
  let lines = text.unicodeScalars.split(separator: "\n", omittingEmptySubsequences: false).dropLast().map { String($0) }
  #expect(lines.count == 4)
  for size in [1, 2, 3, 7, 64, 1000, bytes.count] {
    var splitter = LineSplitter()
    var read: [String] = []
    for start in stride(from: 0, to: bytes.count, by: size) { read += splitter.add(bytes[start..<min(start + size, bytes.count)]) }
    #expect(read == lines, "\(size) bytes at a time")
    #expect(String(decoding: splitter.partial, as: UTF8.self) == "last, unfinished")
    #expect(splitter.add(Data()) == [])
  }
}

@Test func anOutputPastTheLimitKeepsTheSameHoweverItStreams() {
  let line = "wärn: 🧵 something happened\n"
  let whole = String(repeating: line, count: 4 * ToolOutput.limit / line.unicodeScalars.count)
  let scalars = Array(whole.unicodeScalars)
  func text(_ range: Range<Int>) -> String {
    var view = String.UnicodeScalarView()
    view.append(contentsOf: scalars[range])
    return String(view)
  }
  let expected = ToolOutput.capped(whole)
  #expect(expected.contains("[\(scalars.count - 2 * ToolOutput.Kept.keep) characters left out]"))
  // It is cut as it streams and again as it is saved.
  #expect(expected.unicodeScalars.count <= ToolOutput.limit)
  #expect(ToolOutput.capped(expected) == expected)
  for size in [997, 50_000, ToolOutput.limit, 2 * ToolOutput.limit] {
    let first = ToolOutput.limit + 1
    var kept = ToolOutput.Kept(text(0..<first))
    for start in stride(from: first, to: scalars.count, by: size) { kept.append(text(start..<min(start + size, scalars.count))) }
    #expect(kept.text == expected, "\(size) at a time")
  }
}

/// What is saved says how much the command wrote past what is kept.
@Test(.timeLimit(.minutes(1))) func aSavedOutputSaysHowMuchWasLeftOut() async throws {
  let folder = FileManager.default.temporaryDirectory.appendingPathComponent("woven-output-\(UUID().uuidString)")
  let socket = "/tmp/wvo-\(UUID().uuidString.prefix(8)).sock"
  var options = WovenServer.Options(dataFolder: folder, socketPath: socket, listen: nil, appVersion: "test", machineName: "test",
                                    tailnet: StandInTailnet(), runtimes: [PrintingRuntime()], discoveryInterval: .seconds(3600))
  options.secretStore = FileSecretStore(file: folder.appendingPathComponent("secrets.json"))
  let server = try await WovenServer.start(options)
  defer { server.stopLater() }
  let client = Client(transport: try await connectWebSocket(.unix(path: socket)))
  _ = try await client.open(Hello(role: .ui, machine: Machine(id: "ui", name: "UI"), appVersion: "test"))
  let session = try await client.call(CreateSession(runtime: PrintingRuntime.kind, title: "Chat"))
  let subscription = try await client.subscribe(SubscribeSession(sessionID: session.id))
  _ = try await client.call(SendTurn(sessionID: session.id, text: "print"))
  for try await event in subscription.events where event == .runState(.idle) { break }

  let outputs = try await server.library.items(sessionID: session.id, limit: 10).compactMap { item -> String? in
    if case .toolCall(let call) = item.content { call.output } else { nil }
  }
  let left = PrintingRuntime.pieces * PrintingRuntime.piece.count - 2 * ToolOutput.Kept.keep
  #expect(outputs.count == 1)
  #expect(outputs.first?.contains("\n\n[\(left) characters left out]\n\n") == true)
}

/// Runs one command each turn, which prints three times what is kept.
private final class PrintingRuntime: Runtime {
  static let kind = RuntimeKind(rawValue: "printer")
  static let piece = String(repeating: "x", count: 1024)
  static let pieces = 3 * ToolOutput.limit / 1024
  var kind: RuntimeKind { Self.kind }
  func open(_ start: RuntimeStart) async throws -> any RuntimeSession { PrintingSession() }
}

private final class PrintingSession: RuntimeSession {
  let nativeHandle = "printer"
  let events: AsyncStream<RuntimeEvent>
  private let emit: AsyncStream<RuntimeEvent>.Continuation

  init() { (events, emit) = AsyncStream<RuntimeEvent>.makeStream() }

  var configuration: SessionConfiguration { SessionConfiguration() }
  func send(_ turn: Turn) async throws {
    let call = ToolCall(name: "bash", input: "print", kind: .execute)
    emit.yield(.tool(callID: "1", call: call, finished: false))
    for _ in 0..<PrintingRuntime.pieces { emit.yield(.toolOutput(callID: "1", delta: PrintingRuntime.piece)) }
    emit.yield(.tool(callID: "1", call: call, finished: true))
    emit.yield(.turnFinished(failure: nil))
  }
  func steer(_ turn: Turn) async throws -> Bool { false }
  func configure(_ choices: SessionChoices) async throws -> SessionConfiguration { configuration }
  func answer(promptID: String, with answer: PromptAnswer) async throws {}
  func interrupt() async throws {}
  func stop() async { emit.finish() }
}

/// A message of several megabytes, as an agent's image is, is read in time
/// in step with its size.
@Test func aLongLineIsReadOnce() {
  let chunk = Data(repeating: UInt8(ascii: "a"), count: 16 << 10)
  func time(_ chunks: Int) -> Duration {
    ContinuousClock().measure {
      var splitter = LineSplitter()
      for _ in 0..<chunks { _ = splitter.add(chunk) }
      #expect(splitter.add(Data("\n".utf8)).first?.utf8.count == chunks * chunk.count)
    }
  }
  _ = time(64)
  // Looking at the whole line again for each write takes seconds here.
  #expect(time(1024) < .seconds(1))
}
