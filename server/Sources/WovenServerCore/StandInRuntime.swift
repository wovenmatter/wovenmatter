import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Synchronization
import WovenProtocol

/// A runtime that calls no provider, for tests. Each turn answers
/// "Turn N: <text>" (N counts the turns its native session has seen), in two
/// pieces of text, then makes one tool call. A message steered into a turn
/// before its second piece joins that piece: "Turn N: <text> + <message>".
/// A turn whose text starts with "then " is followed by one the stand-in
/// starts by itself, answering "On my own: <text>".
/// A turn `woven NAME {arguments}` instead calls that Woven tool through the
/// session's tool socket, as a runtime's MCP client would, or in this process
/// where the host has no socket, and reports its result. With a gate, that call waits until a message is steered into the
/// turn, and the steer is answered only once the call returns, as a runtime
/// that takes mid-turn input at the end of a tool round would.
/// `code woven NAME {arguments}` makes that call from a script, as a
/// harness's code mode does: one `.code` call that holds it.
/// `mcp SERVER NAME {arguments}` calls a tool of that MCP gateway server
/// through its bridge, as a runtime would.
/// With an opening gate, each open waits until it is opened, as a runtime
/// whose process is slow to start does.
/// `bench KEY=VALUE…` plays a turn shaped like a real working one, for
/// measuring the app (`BenchTurn`): steps of a thought, a sentence and tool
/// calls with outputs, then a long Markdown reply, with a pause between
/// events when it is to look like a turn running for a while.
/// `shell {"command": …, "output": …}` reports one finished shell command.
/// A turn whose text starts with "refuse " fails at once, having said and
/// done nothing, as a runtime that does not take a turn does; one that
/// starts with "hold " says nothing until it is stopped, taking messages
/// steered into it meanwhile; one that starts with "quiet " ends at once
/// having said nothing, as a turn whose model answers with nothing does.
/// It takes any thinking level it is given, as it opens or later, and runs
/// with it, so the choices a session runs with can be seen.
/// Tests that need two harnesses give the second another `kind` ("standInB").
public final class StandInRuntime: Runtime {
  public static let kind = RuntimeKind(rawValue: "standIn")
  public let kind: RuntimeKind

  /// The stand-in's own native storage, which outlives a server the way a
  /// real runtime's session files do.
  public final class NativeStore: Sendable {
    private let sessions = Mutex<[String: Int]>([:])
    private let counts = Mutex<(started: Int, resumed: Int, running: Int)>((0, 0, 0))
    private let directories = Mutex<[String]>([])

    public init() {}

    /// Native sessions started fresh, and resumed.
    public var started: Int { counts.withLock { $0.started } }
    public var resumed: Int { counts.withLock { $0.resumed } }
    /// Sessions open now: opened and not stopped, as processes would be.
    public var running: Int { counts.withLock { $0.running } }
    /// The directory the last session opened works in.
    public var lastDirectory: String? { directories.withLock { $0.last } }

    func opened(in directory: String) { directories.withLock { $0.append(directory) } }

    func opened() { counts.withLock { $0.running += 1 } }
    func stopped() { counts.withLock { $0.running -= 1 } }

    /// Loses a native session, as a runtime does when its files are removed.
    public func forget(_ handle: String) { _ = sessions.withLock { $0.removeValue(forKey: handle) } }
    public func forgetAll() { sessions.withLock { $0.removeAll() } }

    func start() -> String {
      let handle = "stand-in-" + UUID().uuidString.lowercased()
      sessions.withLock { $0[handle] = 0 }
      counts.withLock { $0.started += 1 }
      return handle
    }

    func resume(_ handle: String) -> Bool {
      guard sessions.withLock({ $0[handle] != nil }) else { return false }
      counts.withLock { $0.resumed += 1 }
      return true
    }

    func nextTurn(_ handle: String) -> Int {
      sessions.withLock { sessions in
        let turn = (sessions[handle] ?? 0) + 1
        sessions[handle] = turn
        return turn
      }
    }
  }

  /// Holds each turn after its first piece of text until opened.
  public actor Gate {
    private var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    public init() {}

    public func open() {
      isOpen = true
      for waiter in waiters { waiter.resume() }
      waiters.removeAll()
    }

    package func wait() async {
      if isOpen { return }
      await withCheckedContinuation { waiters.append($0) }
    }

    /// How many wait for it now.
    public var waiting: Int { waiters.count }
  }

  public let store: NativeStore
  public let gate: Gate?
  public let opening: Gate?

  public init(kind: RuntimeKind = StandInRuntime.kind, store: NativeStore = NativeStore(), gate: Gate? = nil,
              opening: Gate? = nil) {
    self.kind = kind
    self.store = store
    self.gate = gate
    self.opening = opening
  }

  public func status() async -> RuntimeStatus {
    RuntimeStatus(runtime: kind, name: "Stand-in", installed: true)
  }

  public func open(_ start: RuntimeStart) async throws -> any RuntimeSession {
    await opening?.wait()
    store.opened(in: start.directory)
    if let handle = start.nativeHandle {
      guard store.resume(handle) else { throw RuntimeError.nativeSessionGone }
      return StandInSession(handle: handle, store: store, gate: gate, tools: start.tools, sessionTools: start.sessionTools,
                            thinking: start.choices.thinking)
    }
    return StandInSession(handle: store.start(), store: store, gate: gate, tools: start.tools, sessionTools: start.sessionTools,
                          thinking: start.choices.thinking)
  }
}

private final class StandInSession: RuntimeSession {
  let nativeHandle: String
  let events: AsyncStream<RuntimeEvent>
  private let emit: AsyncStream<RuntimeEvent>.Continuation
  private let store: StandInRuntime.NativeStore
  private let gate: StandInRuntime.Gate?
  private let turn = Mutex<Task<Void, Never>?>(nil)
  /// Messages steered into the running turn, or nil when none runs.
  private let steered = Mutex<[String]?>(nil)
  /// A `woven` turn's tool call while it is out.
  private let toolRound = Mutex<Task<Void, Never>?>(nil)
  /// The question an "Ask me:" turn waits on, by prompt id.
  private let asked = Mutex<String?>(nil)
  private let tools: ToolAccess?
  private let sessionTools: SessionTools?
  private let running = Mutex(true)

  init(handle: String, store: StandInRuntime.NativeStore, gate: StandInRuntime.Gate?, tools: ToolAccess?,
       sessionTools: SessionTools?, thinking: String?) {
    self.tools = tools
    self.sessionTools = sessionTools
    self.thinking = Mutex(thinking)
    nativeHandle = handle
    (events, emit) = AsyncStream<RuntimeEvent>.makeStream()
    self.store = store
    self.gate = gate
    store.opened()
  }

  /// The thinking level it was given, opening or since, which it runs with.
  private let thinking: Mutex<String?>

  var configuration: SessionConfiguration {
    SessionConfiguration(model: "stand-in", thinking: thinking.withLock { $0 },
                         models: [SessionOption(id: "stand-in", name: "Stand-in")])
  }

  func configure(_ choices: SessionChoices) async throws -> SessionConfiguration {
    if let level = choices.thinking { thinking.withLock { $0 = level } }
    return configuration
  }

  func send(_ input: Turn) async throws {
    let text = input.text
    let emit = emit
    // A turn it does not take is not one of its turns. Its own words come
    // last, after any context it is handed.
    if text.hasPrefix("refuse ") || text.contains("\nrefuse ") {
      emit.yield(.turnFinished(failure: "The stand-in did not take this turn."))
      return
    }
    if text.hasPrefix("hold ") || text.contains("\nhold ") {
      steered.withLock { $0 = [] }
      return
    }
    let number = store.nextTurn(nativeHandle)
    if text.hasPrefix("quiet ") || text.contains("\nquiet ") {
      emit.yield(.turnFinished(failure: nil))
      return
    }
    let gate = gate
    let script = text.hasPrefix("code woven ")
    // "mcp SERVER TOOL ARGS" calls a tool of an MCP gateway server through its bridge.
    let gateway = text.hasPrefix("mcp ")
    if script || gateway || text.hasPrefix("woven ") {
      var tools = tools
      let sessionTools = gateway ? nil : sessionTools
      var rest = text.dropFirst(script ? 11 : gateway ? 4 : 6)
      if gateway {
        let server = rest.prefix { $0 != " " }
        rest = rest.dropFirst(server.count + 1)
        if let launch = tools?.servers.first(where: { $0.name == server }) { tools?.environment = launch.environment } else { tools = nil }
      }
      let parts = rest.split(separator: " ", maxSplits: 1)
      let name = String(parts.first ?? "")
      let arguments = parts.count > 1 ? String(parts[1]) : "{}"
      let call = Task {
        await gate?.wait()
        if let sessionTools { return await Self.callTool(name, arguments: arguments, in: sessionTools) }
        return await Self.callTool(name, arguments: arguments, tools: tools)
      }
      toolRound.withLock { $0 = Task { _ = await call.value } }
      let source = "const result = await tools.woven.\(name)(\(arguments));\nconsole.log(result);"
      if script {
        emit.yield(.tool(callID: "woven-\(number)", call: ToolCall(
          name: "execute", input: source, kind: .code, calls: [ToolCall(name: "woven." + name, input: arguments)]), finished: false))
      }
      turn.withLock { $0 = Task {
        let result = await call.value
        let made = ToolCall(name: name, input: arguments, output: result.text, failed: result.failed)
        emit.yield(.tool(callID: "woven-\(number)", call: !script ? made : ToolCall(
          name: "execute", input: source, output: result.text, failed: result.failed, kind: .code,
          calls: [ToolCall(name: "woven." + name, input: arguments, output: result.failed ? result.text : "",
                           failed: result.failed)]), finished: true))
        self.toolRound.withLock { $0 = nil }
        emit.yield(.turnFinished(failure: nil))
      } }
      return
    }
    // "shell {"command": …, "output": …}" reports one finished command, as a harness's shell tool does.
    if text.hasPrefix("shell "), let value = try? Wire.decoder.decode(JSONValue.self, from: Data(text.dropFirst(6).utf8)) {
      let input = (try? String(decoding: Wire.encoder.encode(JSONValue.object(["command": value["command"] ?? .null])),
                               as: UTF8.self)) ?? "{}"
      emit.yield(.tool(callID: "shell-\(number)", call: ToolCall(name: "Bash", input: input, output: value["output"]?.string,
                                                                 kind: .execute), finished: true))
      emit.yield(.turnFinished(failure: nil))
      return
    }
    if let bench = BenchTurn(text) {
      turn.withLock { $0 = Task { await bench.play(number: number, emit: emit) } }
      return
    }
    // A turn that says "Ask me:" asks a question and ends once it is answered or dismissed.
    if text.contains("Ask me:") {
      let id = "ask-\(number)"
      asked.withLock { $0 = id }
      emit.yield(.prompt(Prompt(id: id, kind: .question, text: "Which colour?",
                                options: [PromptOption(id: "red", name: "Red"), PromptOption(id: "blue", name: "Blue")])))
      return
    }
    steered.withLock { $0 = [] }
    let task = Task { [self] in
      emit.yield(.text("Turn \(number): "))
      await gate?.wait()
      if Task.isCancelled { return }
      emit.yield(.text(([text] + (self.steered.withLock { $0 } ?? [])).joined(separator: " + ")))
      emit.yield(.messageFinished)
      emit.yield(.tool(callID: "echo-\(number)", call: ToolCall(name: "echo", input: "{\"text\":\"\(text)\"}"), finished: false))
      emit.yield(.tool(callID: "echo-\(number)", call: ToolCall(name: "echo", input: "{\"text\":\"\(text)\"}", output: text),
                       finished: true))
      self.steered.withLock { $0 = nil }
      emit.yield(.turnFinished(failure: nil))
      guard text.hasPrefix("then ") else { return }
      emit.yield(.text("On my own: \(text)"))
      emit.yield(.messageFinished)
      emit.yield(.turnFinished(failure: nil))
    }
    turn.withLock { $0 = task }
  }

  func steer(_ input: Turn) async throws -> Bool {
    if let round = toolRound.withLock({ $0 }) {
      await gate?.open()
      await round.value
      return true
    }
    return steered.withLock { steered in
      guard steered != nil else { return false }
      steered?.append(input.text)
      return true
    }
  }

  func answer(promptID: String, with answer: PromptAnswer) async throws {
    emit.yield(.promptResolved(id: promptID))
    guard asked.withLock({ id in defer { if id == promptID { id = nil } }; return id == promptID }) else { return }
    // Recorded as a question call, as a runtime with a question tool records it.
    let answered: [String]? = if case .option(let id) = answer { [id] } else { nil }
    emit.yield(.tool(callID: promptID, call: ToolCall(
      name: "question", input: "{}", kind: .question,
      questions: [ToolQuestion(title: "Colour", text: "Which colour?", options: ["Red", "Blue"], answer: answered)]), finished: true))
    if case .declined = answer {
      emit.yield(.turnFinished(failure: nil))
      return
    }
    emit.yield(.text("You answered."))
    emit.yield(.messageFinished)
    emit.yield(.turnFinished(failure: nil))
  }

  /// One call in this process.
  private static func callTool(_ name: String, arguments: String, in tools: SessionTools) async -> (text: String, failed: Bool) {
    let value = (try? JSONDecoder().decode(JSONValue.self, from: Data(arguments.utf8))) ?? .object([:])
    let result = await tools.call(name, arguments: value)
    let text = result.content.compactMap { if case .text(let text) = $0 { text } else { nil } }.joined(separator: "\n")
    return (text, result.isError)
  }

  /// One MCP `tools/call` over the tool socket: the key, then the request.
  private static func callTool(_ name: String, arguments: String, tools: ToolAccess?) async -> (text: String, failed: Bool) {
    guard let tools, let socketPath = tools.arguments.last, let key = tools.environment["WOVEN_MCP_KEY"] else {
      return ("No Woven tools.", true)
    }
    return await withCheckedContinuation { continuation in
      Thread.detachNewThread {
        continuation.resume(returning: mcpCall(socketPath: socketPath, key: key, name: name, arguments: arguments))
      }
    }
  }

  private static func mcpCall(socketPath: String, key: String, name: String, arguments: String) -> (text: String, failed: Bool) {
    #if canImport(Glibc)
    let fd = socket(AF_UNIX, Int32(SOCK_STREAM.rawValue), 0)
    #else
    let fd = socket(AF_UNIX, SOCK_STREAM, 0)
    #endif
    defer { close(fd) }
    var address = sockaddr_un()
    address.sun_family = sa_family_t(AF_UNIX)
    let bytes = Array(socketPath.utf8)
    withUnsafeMutableBytes(of: &address.sun_path) { buffer in
      for (index, byte) in bytes.prefix(buffer.count - 1).enumerated() { buffer[index] = byte }
    }
    let connected = withUnsafePointer(to: &address) {
      $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
    }
    guard connected == 0 else { return ("The tool socket is not there.", true) }
    let request = #"{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"\#(name)","arguments":\#(arguments)}}"#
    let lines = Array((#"{"key":"\#(key)"}"# + "\n" + request + "\n").utf8)
    _ = lines.withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
    var received = Data()
    var chunk = [UInt8](repeating: 0, count: 65536)
    while !received.contains(10) {
      let count = read(fd, &chunk, chunk.count)
      if count <= 0 { break }
      received.append(contentsOf: chunk[0..<count])
    }
    guard let reply = try? JSONDecoder().decode(JSONValue.self, from: received.prefix { $0 != 10 }),
          let result = reply["result"] else { return ("No answer.", true) }
    let text = (result["content"]?.array ?? []).compactMap { $0["text"]?.string }.joined(separator: "\n")
    return (text, result["isError"]?.bool ?? false)
  }

  func interrupt() async throws {
    turn.withLock { $0?.cancel() }
    steered.withLock { $0 = nil }
    emit.yield(.turnFinished(failure: nil))
  }

  func stop() async {
    turn.withLock { $0?.cancel() }
    if running.withLock({ running in defer { running = false }; return running }) { store.stopped() }
    emit.yield(.exited)
    emit.finish()
  }
}

/// A `bench` turn: `bench calls=40 thoughts=4 words=400 output=3000 pace=0 seed=7`.
/// Its steps each have a thought, a sentence and their share of `calls`
/// tool calls, each with about `output` characters of output; its reply is
/// about `words` words of Markdown with a list, code and a table. Its text
/// comes from `seed` and the turn's number, so a chat seeded twice reads
/// the same. With `pace` milliseconds, it pauses that long between events.
struct BenchTurn: Sendable {
  var calls = 12
  var thoughts = 3
  var words = 300
  var output = 2_000
  var pace = 0
  var seed = 1

  init?(_ text: String) {
    let parts = text.split(separator: " ")
    guard parts.first == "bench" else { return nil }
    for part in parts.dropFirst() {
      let pair = part.split(separator: "=", maxSplits: 1)
      guard pair.count == 2, let value = Int(pair[1]), value >= 0 else { continue }
      switch pair[0] {
      case "calls": calls = value
      case "thoughts": thoughts = value
      case "words": words = value
      case "output": output = value
      case "pace": pace = value
      case "seed": seed = value
      default: break
      }
    }
  }

  func play(number: Int, emit: AsyncStream<RuntimeEvent>.Continuation) async {
    var words = BenchWords(seed: UInt64(seed) &* 1_000_003 &+ UInt64(number))
    let steps = max(1, thoughts)
    var made = 0
    for step in 0..<steps {
      if thoughts > 0 {
        guard await pause() else { return }
        emit.yield(.tool(callID: "think-\(number)-\(step)", call: ToolCall(
          name: "reasoning", input: "", output: words.prose(60), kind: .thinking), finished: true))
      }
      guard await pause() else { return }
      emit.yield(.text(words.prose(24)))
      emit.yield(.messageFinished)
      let share = calls / steps + (step < calls % steps ? 1 : 0)
      for _ in 0..<share {
        made += 1
        let id = "bench-\(number)-\(made)"
        let (name, kind, input) = words.call()
        guard await pause() else { return }
        emit.yield(.tool(callID: id, call: ToolCall(name: name, input: input, title: words.title(name), kind: kind), finished: false))
        guard await pause() else { return }
        emit.yield(.tool(callID: id, call: ToolCall(name: name, input: input, output: words.lines(output),
                                                   title: words.title(name), kind: kind), finished: true))
      }
    }
    let reply = words.markdown(self.words)
    var start = reply.startIndex
    while start < reply.endIndex {
      guard await pause() else { return }
      let end = reply.index(start, offsetBy: 400, limitedBy: reply.endIndex) ?? reply.endIndex
      emit.yield(.text(String(reply[start..<end])))
      start = end
    }
    emit.yield(.messageFinished)
    emit.yield(.turnFinished(failure: nil))
  }

  /// Waits `pace`, and says whether the turn goes on.
  private func pause() async -> Bool {
    if pace > 0 { try? await Task.sleep(for: .milliseconds(pace)) }
    return !Task.isCancelled
  }
}

/// Words for bench turns, from a seed.
private struct BenchWords {
  private var state: UInt64
  private static let vocabulary = ("the of and to in is that for it as with was on be by this are or from at which an "
    + "server panel scroll layout transcript reply window frame render update view model state chat machine library "
    + "session item tool call output input result value change index offset height width stack thread queue cache "
    + "memory budget measure profile sample trace commit draw text folder sidebar build test branch review").split(separator: " ")

  init(seed: UInt64) { state = seed | 1 }

  private mutating func next(_ bound: Int) -> Int {
    state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
    return Int((state >> 33) % UInt64(max(1, bound)))
  }

  private mutating func word() -> Substring { Self.vocabulary[next(Self.vocabulary.count)] }

  mutating func prose(_ count: Int) -> String {
    var sentences: [String] = []
    var sentence: [Substring] = []
    for _ in 0..<max(1, count) {
      sentence.append(word())
      if sentence.count > 7 + next(10) {
        sentences.append(sentence.joined(separator: " ").capitalizedFirst + ".")
        sentence = []
      }
    }
    if !sentence.isEmpty { sentences.append(sentence.joined(separator: " ").capitalizedFirst + ".") }
    return sentences.joined(separator: " ")
  }

  mutating func title(_ name: String) -> String {
    switch name {
    case "read": "Read \(word())/\(word()).swift"
    case "edit": "Edit \(word())/\(word()).swift"
    case "search": "Search for \(word()) \(word())"
    default: "Run \(word()) \(word())"
    }
  }

  mutating func call() -> (name: String, kind: ToolKind, input: String) {
    switch next(4) {
    case 0: ("read", .read, #"{"path":"/tmp/bench/\#(word())/\#(word()).swift"}"#)
    case 1: ("edit", .edit, #"{"path":"/tmp/bench/\#(word()).swift","old":"\#(word())","new":"\#(word())"}"#)
    case 2: ("search", .search, #"{"query":"\#(word()) \#(word())"}"#)
    default: ("bash", .execute, #"{"command":"swift build --product \#(word())"}"#)
    }
  }

  mutating func lines(_ characters: Int) -> String {
    var text = ""
    var line = 1
    while text.count < characters {
      text += String(format: "%5d  ", line) + prose(10) + "\n"
      line += 1
    }
    return text
  }

  mutating func markdown(_ count: Int) -> String {
    let share = max(10, count / 4)
    var parts = ["## " + prose(5).dropLast(), prose(share)]
    parts.append((0..<5).map { _ in "- " + prose(10) }.joined(separator: "\n"))
    parts.append("```swift\n" + (0..<12).map { index in "let value\(index) = compute(\(index), \"\(word())\")" }
      .joined(separator: "\n") + "\n```")
    parts.append("| Name | Value | Note |\n|---|---|---|\n"
      + (0..<6).map { _ in "| \(word()) | \(next(1_000)) | \(prose(4)) |" }.joined(separator: "\n"))
    parts.append(prose(share))
    return parts.joined(separator: "\n\n")
  }
}

private extension String {
  var capitalizedFirst: String { prefix(1).uppercased() + dropFirst() }
}
