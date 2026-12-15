import Foundation
import Synchronization
import WovenLibrary
import WovenProtocol

/// One Woven tool: what an agent sees (name, description, input and output
/// schemas) and how this server carries it out. Adding a tool is one entry in
/// `catalog`.
struct WovenTool: Sendable {
  var name: String
  var description: String
  /// The JSON Schema of its arguments.
  var input: JSONValue
  /// The JSON Schema of its value: the `structuredContent` of each success,
  /// always an object.
  var output: JSONValue
  /// Its results can hold images beside its value (screenshots).
  var images = false
  /// It changes nothing.
  var readOnly = false
  /// Offered to bots too; bots have their own tools for bots and the Forum.
  var forBots = true
  /// A session or a bot may use it when it may use one of these; none means always.
  var groups: Set<ToolGroup> = []
  var run: @Sendable (ToolRequest) async throws -> ToolResult
}

/// One call being carried out.
struct ToolRequest: Sendable {
  let arguments: Arguments
  let caller: ToolCaller
  let tools: WovenTools
  let name: String
  /// It came from another machine's server.
  let forwarded: Bool
  /// The file a bot's `send_file` names, as the bots runtime read it from the bot's files.
  var botFile: BotFile? = nil

  /// Sends this same call to `machineID`'s server when it is not this
  /// machine, and returns its result; nil means carry it out here. A call
  /// that came from another server is never sent on again.
  func forward(to machineID: String, timeout: Duration? = nil) async throws -> ToolResult? {
    try await tools.forward(self, to: machineID, timeout: timeout)
  }
}

/// A tool's arguments, read with messages an agent can act on.
struct Arguments: Sendable {
  let value: JSONValue

  func string(_ key: String) throws -> String {
    guard let text = optionalString(key), !text.isEmpty else { throw ToolFailure("Give `\(key)`.") }
    return text
  }

  func optionalString(_ key: String) -> String? { value[key]?.string }
  func int(_ key: String) -> Int? { value[key]?.int }
  func bool(_ key: String) -> Bool? { value[key]?.bool }
  subscript(_ key: String) -> JSONValue? { value[key] }
}

/// A failure the agent reads as the tool's result.
struct ToolFailure: Error, CustomStringConvertible {
  let description: String
  init(_ description: String) { self.description = description }
}

/// The Woven MCP on this server: the one catalog, carried out here, with the
/// calls that concern another machine forwarded to that machine's server and
/// the browser, computer-use and preview calls handed to a Mac's UI.
final class WovenTools: Sendable {
  let library: Library
  let sessions: SessionManager
  let databases: Databases
  let peers: PeerSync
  let bots: BotsHost
  let ui = UIToolBroker()
  let background: BackgroundBrowsers
  /// Chat sessions' subagents: their reports, waits, questions and Stop.
  let subagents: Subagents
  /// Reads the pull requests and runs chats here watch.
  let pullRequests: PullRequestWatcher?
  let starts = SessionStarts()
  /// How long `start_session` and `send_to_session` wait for a session's
  /// runtime before they reply that it is still opening.
  let replyLimit = Mutex(Duration.seconds(30))
  let catalog: [WovenTool]
  private let byName: [String: WovenTool]

  init(background: BackgroundBrowsers, library: Library, sessions: SessionManager, databases: Databases, peers: PeerSync, bots: BotsHost,
       pullRequests: PullRequestWatcher? = nil) {
    self.background = background
    self.pullRequests = pullRequests
    self.library = library
    self.sessions = sessions
    self.databases = databases
    self.peers = peers
    self.bots = bots
    subagents = Subagents(library: library, sessions: sessions, peers: peers) { [bots] request in
      try await bots.call(request, caller: WovenTools.localCaller)
    }
    catalog = wovenToolCatalog()
    byName = Dictionary(catalog.map { ($0.name, $0) }, uniquingKeysWith: { first, _ in first })
  }

  var machineID: String { library.machineID }

  /// The catalog as MCP's `tools/list` describes it; `enabled` leaves out
  /// the tools of the other groups.
  func listing(forBots: Bool = false, enabled: Set<ToolGroup>? = nil) -> [JSONValue] {
    catalog.filter { (!forBots || $0.forBots) && Self.allowed($0, enabled) }.map { tool in
      var entry: [String: JSONValue] = [
        "name": .string(tool.name), "description": .string(tool.description), "inputSchema": tool.input,
        "outputSchema": tool.output, "annotations": .object(["readOnlyHint": .bool(tool.readOnly)]),
      ]
      // For a runtime that gives a script the images with the value (Pi Durable).
      if tool.images { entry["_meta"] = .object(["wovenImages": .bool(true)]) }
      return .object(entry)
    }
  }

  /// Carries out one call. Every failure comes back as an error result. `botGroups` are the
  /// groups a bot caller may use, as the read that let it call found them; nil reads them here.
  func call(_ name: String, arguments: JSONValue, caller: ToolCaller, forwarded: Bool = false,
            botGroups: Set<ToolGroup>? = nil, botFile: BotFile? = nil) async -> ToolResult {
    guard let tool = byName[name] else { return .error("Woven has no tool \(name).") }
    guard tool.forBots || caller.botID == nil else { return .error("Bots cannot use \(name).") }
    // A forwarded call was allowed by the caller's own server.
    if !forwarded, let group = tool.groups.min(by: { $0.rawValue < $1.rawValue }) {
      if let sessionID = caller.sessionID, !Self.allowed(tool, await enabledGroups(sessionID: sessionID)) {
        return .error("\(group.title) is disabled for this session.")
      }
      if caller.sessionID == nil, let botID = caller.botID {
        let enabled = if let botGroups { botGroups } else { await enabledGroups(botID: botID) }
        if !Self.allowed(tool, enabled) { return .error("\(group.title) is disabled for this bot.") }
      }
    }
    let arguments: JSONValue = if case .object = arguments { arguments } else { .object([:]) }
    var caller = caller
    if !forwarded {
      // A chat session's mode and tool groups now, which its own server
      // alone knows: the ceiling of what it starts or changes, for the tools that do.
      let limited = caller.isChatSession && Self.ceilingTools.contains(name)
      let ceiling = limited ? await subagents.ceiling(of: caller.sessionID ?? "") : nil
      caller.permission = ceiling?.mode
      caller.permissionRank = ceiling?.rank
      caller.toolGroups = limited ? await enabledGroups(sessionID: caller.sessionID ?? "") : nil
      // The bot chat a bot starts a session from, which this machine, its host, holds.
      if caller.sessionID == nil, let botID = caller.botID {
        caller.botChatID = try? await library.botChatSession(botID: botID, conversationID: caller.botConversation?.id,
                                                              unsaved: true)
      }
    }
    let call = ToolRequest(arguments: Arguments(value: arguments), caller: caller, tools: self, name: name, forwarded: forwarded,
                           botFile: botFile)
    do {
      return Self.structured(try await tool.run(call))
    } catch let failure as ToolFailure {
      return .error(failure.description)
    } catch {
      return .error(ProtocolError(error).message)
    }
  }

  /// A success always carries its value, which MCP clients require of a tool
  /// with an output schema: one that came without it (from a UI or a server
  /// that did not give one) gets its text as `{"text": …}`.
  static func structured(_ result: ToolResult) -> ToolResult {
    guard !result.isError, result.structuredContent == nil else { return result }
    let images = result.content.filter { if case .image = $0 { true } else { false } }
    let text = result.textContent
    return .structured(.object(text.isEmpty ? [:] : ["text": .string(text)]), images: images, meta: result.meta)
  }

  /// The groups a session may use: its own choice, else its runtime's
  /// defaults for new chats on this machine or every machine, else the
  /// defaults for every new chat.
  func enabledGroups(sessionID: String) async -> Set<ToolGroup> {
    await Self.enabledGroups(sessionID: sessionID, in: library)
  }

  static func enabledGroups(sessionID: String, in library: Library) async -> Set<ToolGroup> {
    guard let session = try? await library.session(sessionID) else { return [] }
    if let tools = session.tools { return tools }
    return await defaultGroups(session.runtime, on: session.machineID, in: library)
  }

  /// The groups a new session with `runtime` on `machineID` may use: its
  /// runtime's defaults for new chats there or on every machine, else the
  /// defaults for every new chat.
  static func defaultGroups(_ kind: RuntimeKind, on machineID: String, in library: Library) async -> Set<ToolGroup> {
    let runtime = kind.rawValue
    let own = try? await library.setting("agentDefaults.\(runtime).\(machineID)")
    let shared = try? await library.setting("agentDefaults.\(runtime)")
    if let names = (own ?? shared)?.value["tools"]?.array { return Self.groups(names) }
    if let names = (try? await library.setting(ToolGroup.defaultsSetting))?.value.array { return Self.groups(names) }
    return ToolGroup.standard
  }

  /// The groups a bot may use: its own set, else the set for every bot
  /// (`bots.wovenTools`), else `ToolGroup.standard`.
  func enabledGroups(botID: String) async -> Set<ToolGroup> {
    let access = await library.botsWovenToolsOrRefused()
    return access.allows(botID) ? access.groups(for: botID) : []
  }

  /// Whether `caller` may use the tools of `group`, as `call` and the bridge
  /// decide for them: a caller with neither a session nor a bot is an agent
  /// outside Woven Matter.
  func allows(_ group: ToolGroup, _ caller: ToolCaller) async -> Bool {
    if let sessionID = caller.sessionID { return await enabledGroups(sessionID: sessionID).contains(group) }
    if let botID = caller.botID { return await enabledGroups(botID: botID).contains(group) }
    let outside = await outsideAgents(library)
    return outside.isEnabled && outside.groups.contains(group)
  }

  static func allowed(_ tool: WovenTool, _ enabled: Set<ToolGroup>?) -> Bool {
    guard let enabled, !tool.groups.isEmpty else { return true }
    return !tool.groups.isDisjoint(with: enabled)
  }

  private static func groups(_ names: [JSONValue]) -> Set<ToolGroup> {
    Set(names.compactMap { $0.string.flatMap(ToolGroup.init(rawValue:)) })
  }

  /// The tools whose sessions may run with no more permission than the chat session that calls them,
  /// or be given no approval its own mode would ask the person for.
  static let ceilingTools: Set<String> = ["start_session", "configure_session", "create_scheduled_task", "change_scheduled_task",
                                          "answer_session"]

  /// With `timeout`, an owner that does not answer within it fails the call,
  /// which it may still carry out.
  func forward(_ call: ToolRequest, to owner: String, timeout: Duration? = nil) async throws -> ToolResult? {
    guard owner != machineID else { return nil }
    let name = (try? await library.machine(owner))?.name ?? "That machine"
    guard !call.forwarded else {
      throw ToolFailure("This call was forwarded to the wrong machine; \(name) owns it.")
    }
    guard let client = await peers.client(for: owner) else {
      throw ToolFailure("\(name) is not reachable right now, so this cannot be done until it is back.")
    }
    do {
      return try await client.call(CallTool(name: call.name, arguments: call.arguments.value, caller: call.caller), timeout: timeout)
    } catch is CallTimedOut {
      throw ToolFailure("\(name) did not answer in time.")
    } catch let error as ProtocolError {
      throw ToolFailure(error.message)
    } catch {
      throw ToolFailure("\(name) is not reachable right now, so this cannot be done until it is back.")
    }
  }

  /// Where work in a project runs: `machineID` when given, which must have a folder
  /// in it, else where a new chat in it starts now; and the project's current folder
  /// there. A forwarded call stays on the machine it reached. No `projectID`: the
  /// machine given, default this one, and no folder.
  func place(_ call: ToolRequest) async throws -> (machineID: String, folderID: String?) {
    let given = call.arguments.optionalString("machineID")
    guard let id = call.arguments.optionalString("projectID") else { return (given ?? machineID, nil) }
    let online = await peers.onlineMachineIDs().union([machineID])
    guard let project = try await library.project(id, online: online) else { throw ToolFailure("No project \(id).") }
    let machine = given ?? (call.forwarded ? machineID : project.preferredMachineID ?? machineID)
    guard let folder = project.current(on: machine) else {
      throw ToolFailure("\(project.name) has no folder on that machine; `list_places` shows its machines.")
    }
    return (machine, folder.id)
  }

  /// The machine whose app the person sent the session's latest message
  /// from, while its host is open.
  func sendingMachine(of sessionID: String) async -> String? {
    await sessions.openHost(for: sessionID)?.sendingMachine
  }

  /// The machine whose Woven Matter app carries out a caller's browser call.
  /// It is the Mac the person sent the message the caller's turn answers
  /// from (`fromMachine`), while the app is open there. Otherwise, of this
  /// machine and every linked one with the app open, it is the one the
  /// person used most recently, by each Mac's own count of the seconds since
  /// its last keyboard, mouse or trackpad input; a tie goes to this machine,
  /// then to the lowest machine identifier, and a Mac that cannot say ranks
  /// last. `note` says why it is not the Mac the person sent from. Nil when
  /// the app is open on none that answered within a few seconds.
  func browserWindow(for caller: ToolCaller) async -> (machineID: String, note: String?)? {
    var senderAnswered = false
    if let from = caller.fromMachine {
      if from == machineID {
        senderAnswered = true
        if ui.hasUI { return (from, nil) }
      } else if let client = await peers.client(for: from),
                let reply = try? await client.call(BrowserWindowStatus(), timeout: .seconds(3)) {
        senderAnswered = true
        if reply.open { return (from, nil) }
      }
    }
    var open: [(idle: Double, mine: Int, machineID: String)] = []
    let local = ui.browserWindow
    if local.open { open.append((local.idleSeconds ?? .infinity, 0, machineID)) }
    let linked = await peers.linked()
    await withTaskGroup(of: (idle: Double, mine: Int, machineID: String)?.self) { group in
      for (peerID, client) in linked where peerID != caller.fromMachine {
        group.addTask {
          guard let reply = try? await client.call(BrowserWindowStatus(), timeout: .seconds(3)), reply.open else { return nil }
          return (reply.idleSeconds ?? .infinity, 1, peerID)
        }
      }
      for await candidate in group { if let candidate { open.append(candidate) } }
    }
    guard let chosen = open.min(by: { ($0.idle, $0.mine, $0.machineID) < ($1.idle, $1.mine, $1.machineID) })?.machineID else {
      return nil
    }
    guard let from = caller.fromMachine else { return (chosen, nil) }
    let senderName: String? = (try? await library.machine(from))?.name
    let sender = senderName.map { "\($0), where the person sent their message from" } ?? "the Mac the person sent their message from"
    let used = (try? await library.machine(chosen))?.name ?? "another Mac"
    let why = senderAnswered ? "Woven Matter is not open on \(sender)" : "\(sender)\(senderName == nil ? "" : ",") cannot be reached"
    return (chosen, "\(why.prefix(1).uppercased() + why.dropFirst()), so this used the window on \(used).")
  }

  /// How the server's own handlers see a tool's request: a local caller.
  var localCaller: Caller { Self.localCaller }
  static let localCaller = Caller(origin: .local, hello: Hello(role: .ui, machine: Machine(id: "woven-tools", name: "Woven tools"),
                                                               appVersion: ""))
}

func registerTools(_ router: inout Router, tools: WovenTools) {
  router.on(CallTool.self) { request, caller in
    guard caller.hello.role == .server else { throw ProtocolError(.refused, "Only another machine's server calls tools here.") }
    return await tools.call(request.name, arguments: request.arguments, caller: request.caller, forwarded: true)
  }
  router.subscription(SubscribeUITools.self) { _, caller in
    guard case .local = caller.origin, caller.hello.role == .ui else {
      throw ProtocolError(.refused, "Only the UI on this Mac carries out its browser and computer tools.")
    }
    return (Done(), tools.ui.subscribe().throwing)
  }
  router.on(BrowserWindowStatus.self) { _, caller in
    guard caller.hello.role == .server else { throw ProtocolError(.refused, "Only another machine's server asks this.") }
    return tools.ui.browserWindow
  }
  router.on(UpdateApp.self) { _, _ in
    guard MachinePlatform.current == .mac else {
      throw ProtocolError(.badRequest, "A Linux machine's server is updated from a Mac, over SSH.")
    }
    try await tools.ui.updateApp()
    return Done()
  }
  router.on(AnswerUITool.self) { request, caller in
    guard case .local = caller.origin else { throw ProtocolError(.refused, "Only the UI on this Mac answers these.") }
    tools.ui.answer(request.id, request.result)
    return Done()
  }
}

/// Where a part made before the catalog finds it once it exists.
final class ToolsLink: Sendable {
  private let tools = Mutex<WovenTools?>(nil)
  func attach(_ value: WovenTools) { tools.withLock { $0 = value } }
  var current: WovenTools? { tools.withLock { $0 } }
}
