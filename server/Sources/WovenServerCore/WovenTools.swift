import Foundation
import Synchronization
import WovenLibrary
import WovenProtocol

/// One Woven tool: what an agent sees (name, description, input and output
/// schemas) and how this server carries it out. Adding a tool is one entry in
/// `catalog`.
package struct WovenTool: Sendable {
  package var name: String
  package var description: String
  /// The JSON Schema of its arguments.
  package var input: JSONValue
  /// The JSON Schema of its value: the `structuredContent` of each success,
  /// always an object.
  package var output: JSONValue
  /// Its results can hold images beside its value (screenshots).
  package var images = false
  /// It changes nothing.
  package var readOnly = false
  /// Offered to channels too; channels have their own tools for channels.
  package var forChannels = true
  /// A session or a channel may use it when it may use one of these; none means always.
  package var groups: Set<ToolGroup> = []
  package var run: @Sendable (ToolRequest) async throws -> ToolResult

  package init(name: String, description: String, input: JSONValue, output: JSONValue, images: Bool = false,
               readOnly: Bool = false, forChannels: Bool = true, groups: Set<ToolGroup> = [],
               run: @escaping @Sendable (ToolRequest) async throws -> ToolResult) {
    self.name = name
    self.description = description
    self.input = input
    self.output = output
    self.images = images
    self.readOnly = readOnly
    self.forChannels = forChannels
    self.groups = groups
    self.run = run
  }
}

/// One call being carried out.
package struct ToolRequest: Sendable {
  package let arguments: Arguments
  package let caller: ToolCaller
  package let tools: WovenTools
  package let name: String
  /// It came from another machine's server.
  package let forwarded: Bool
  /// The file a channel's `send_file` names, as the channels runtime read it from the channel's files.
  package var channelFile: ChannelFile? = nil
  /// The channel turn a `request_secret` call came in, which its card closes with.
  package var channelTurn: UUID? = nil

  /// Sends this same call to `machineID`'s server when it is not this
  /// machine, and returns its result; nil means carry it out here. A call
  /// that came from another server is never sent on again.
  package func forward(to machineID: String, timeout: Duration? = nil) async throws -> ToolResult? {
    try await tools.forward(self, to: machineID, timeout: timeout)
  }

  /// Whether the caller's own files are on this machine, for an app to embed:
  /// not a channel's, which are on another, nor an agent's on an iPhone or
  /// iPad, which has none.
  package var hasFilesHere: Bool {
    get async {
      guard caller.channelID == nil else { return false }
      return (try? await tools.library.machine(tools.machineID))?.platform.isDevice != true
    }
  }
}

/// A tool's arguments, read with messages an agent can act on.
package struct Arguments: Sendable {
  package let value: JSONValue

  package init(value: JSONValue) { self.value = value }

  package func string(_ key: String) throws -> String {
    guard let text = optionalString(key), !text.isEmpty else { throw ToolFailure("Give `\(key)`.") }
    return text
  }

  package func optionalString(_ key: String) -> String? { value[key]?.string }
  package func int(_ key: String) -> Int? { value[key]?.int }
  package func bool(_ key: String) -> Bool? { value[key]?.bool }
  package subscript(_ key: String) -> JSONValue? { value[key] }
}

/// What a machine adds to the Woven tools: the other machines' servers.
/// A device has none; what needs them fails there plainly.
package protocol ToolsHost: Sendable {
  func callChannel(_ request: JSONValue) async throws -> JSONValue
  /// Carries `call` out on `owner`'s server, named `name`, and returns its
  /// result. With `timeout`, an owner that does not answer within it fails
  /// the call, which it may still carry out.
  func forward(_ call: ToolRequest, to owner: String, named name: String, timeout: Duration?) async throws -> ToolResult
  /// What the sessions of each other machine in `machineIDs` that answers are doing now.
  func runStates(of machineIDs: Set<String>) async -> [String: [String: SessionRunState]]
  /// The other machines reached now.
  func onlineMachineIDs() async -> Set<String>
}

/// The Woven MCP on this host: the one catalog, carried out here, with the
/// calls that concern another machine handed to `host`.
package final class WovenTools: Sendable {
  package let library: Library
  package let sessions: SessionManager
  package let host: (any ToolsHost)?
  package let peers: (any Peers)?
  /// What the apps' own data is read and saved through.
  package let appData: AppData
  /// Chat sessions' subagents: their reports, waits, questions and Stop.
  package let subagents: Subagents
  package let starts = SessionStarts()
  /// How long `start_session` and `send_to_session` wait for a session's
  /// runtime before they reply that it is still opening.
  package let replyLimit = Mutex(Duration.seconds(30))
  package let catalog: [WovenTool]
  private let byName: [String: WovenTool]

  /// `catalog` is the core's tools (`coreTools`), with a machine's own.
  /// `peers` are where the subagents of this host's sessions reach the
  /// other machines.
  package init(library: Library, sessions: SessionManager, catalog: [WovenTool], host: (any ToolsHost)?,
               peers: (any Peers)?, appData: AppData) {
    self.library = library
    self.sessions = sessions
    self.host = host
    self.peers = peers
    self.appData = appData
    subagents = Subagents(library: library, sessions: sessions, peers: peers) { request in
      guard let host else { throw ProtocolError(.failed, "No channels here.") }
      return try await host.callChannel(request)
    }
    self.catalog = catalog
    byName = Dictionary(catalog.map { ($0.name, $0) }, uniquingKeysWith: { first, _ in first })
  }

  package var machineID: String { library.machineID }

  /// The catalog as MCP's `tools/list` describes it; `enabled` leaves out
  /// the tools of the other groups.
  package func listing(forChannels: Bool = false, enabled: Set<ToolGroup>? = nil) -> [JSONValue] {
    offered(forChannels: forChannels, enabled: enabled).map { tool in
      var entry: [String: JSONValue] = [
        "name": .string(tool.name), "description": .string(tool.description), "inputSchema": tool.input,
        "outputSchema": tool.output, "annotations": .object(["readOnlyHint": .bool(tool.readOnly)]),
      ]
      // For a runtime that gives a script the images with the value (Pi Durable).
      if tool.images { entry["_meta"] = .object(["wovenImages": .bool(true)]) }
      return .object(entry)
    }
  }

  /// The tools of the catalog a caller is offered.
  package func offered(forChannels: Bool = false, enabled: Set<ToolGroup>? = nil) -> [WovenTool] {
    catalog.filter { (!forChannels || $0.forChannels) && Self.allowed($0, enabled) }
  }

  /// Carries out one call. Every failure comes back as an error result. `channelGroups` are the
  /// groups a channel caller may use, as the read that let it call found them; nil reads them here.
  package func call(_ name: String, arguments: JSONValue, caller: ToolCaller, forwarded: Bool = false,
                    channelGroups: Set<ToolGroup>? = nil, channelFile: ChannelFile? = nil,
                    channelTurn: UUID? = nil) async -> ToolResult {
    guard let tool = byName[name] else { return .error("Woven has no tool \(name).") }
    guard tool.forChannels || caller.channelID == nil else { return .error("Channels cannot use \(name).") }
    // A forwarded call was allowed by the caller's own server.
    if !forwarded, let group = tool.groups.min(by: { $0.rawValue < $1.rawValue }) {
      if let sessionID = caller.sessionID, !Self.allowed(tool, await enabledGroups(sessionID: sessionID)) {
        return .error("\(group.title) is disabled for this session.")
      }
      if caller.sessionID == nil, let channelID = caller.channelID {
        let enabled = if let channelGroups { channelGroups } else { await enabledGroups(channelID: channelID) }
        if !Self.allowed(tool, enabled) { return .error("\(group.title) is disabled for this channel.") }
      }
    }
    // Never taken for the main chat, whose sessions it could then stop or change.
    guard forwarded || caller.channelID == nil || caller.channelConversation != nil else {
      return .error("A channel's call must name the chat it is made from.")
    }
    // What is left of a deleted thread's work acts for the channel no more. The runtime refuses it
    // first; this catches a call it sent as the deletion was made.
    if !forwarded, let channelID = caller.channelID, let chat = caller.channelConversation,
       (try? await library.isDeletedChannelThread(channelID, chat.id)) != false {
      return .error("This thread was deleted, so its work can no longer use tools.")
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
      // The channel chat a channel starts a session from, which this machine, its host, holds.
      if caller.sessionID == nil, let channelID = caller.channelID {
        caller.channelChatID = try? await library.channelChatSession(channelID: channelID, conversationID: caller.channelConversation?.id,
                                                              unsaved: true)
      }
    }
    let call = ToolRequest(arguments: Arguments(value: arguments), caller: caller, tools: self, name: name, forwarded: forwarded,
                           channelFile: channelFile, channelTurn: channelTurn)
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
  package static func structured(_ result: ToolResult) -> ToolResult {
    guard !result.isError, result.structuredContent == nil else { return result }
    let images = result.content.filter { if case .image = $0 { true } else { false } }
    let text = result.textContent
    return .structured(.object(text.isEmpty ? [:] : ["text": .string(text)]), images: images, meta: result.meta)
  }

  /// The groups a session may use: its own choice, else its runtime's
  /// defaults for new chats on this machine or every machine, else the
  /// defaults for every new chat. A device's session is given the groups in
  /// `ToolGroup.notOnDevices` only when it or its own device's defaults
  /// choose them.
  package func enabledGroups(sessionID: String) async -> Set<ToolGroup> {
    await Self.enabledGroups(sessionID: sessionID, in: library)
  }

  package static func enabledGroups(sessionID: String, in library: Library) async -> Set<ToolGroup> {
    guard let session = try? await library.session(sessionID) else { return [] }
    if let tools = session.tools { return tools }
    return await defaultGroups(session.runtime, on: session.machineID, in: library)
  }

  /// The groups a new session with `runtime` on `machineID` may use: its
  /// runtime's defaults for new chats there or on every machine, else the
  /// defaults for every new chat. A device's sessions are given the groups
  /// in `ToolGroup.notOnDevices` only when its own defaults choose them.
  package static func defaultGroups(_ kind: RuntimeKind, on machineID: String, in library: Library) async -> Set<ToolGroup> {
    let runtime = kind.rawValue
    let own = try? await library.setting("agentDefaults.\(runtime).\(machineID)")
    let shared = try? await library.setting("agentDefaults.\(runtime)")
    let defaults: Set<ToolGroup>
    if let names = (own ?? shared)?.value["tools"]?.array {
      if own?.value["tools"] != nil { return groups(names) }
      defaults = groups(names)
    } else if let names = (try? await library.setting(ToolGroup.defaultsSetting))?.value.array {
      defaults = groups(names)
    } else {
      defaults = ToolGroup.standard
    }
    guard (try? await library.machine(machineID))?.platform.isDevice == true else { return defaults }
    return defaults.subtracting(ToolGroup.notOnDevices)
  }

  /// The groups a channel may use: its own set, else the set for every channel
  /// (`channels.wovenTools`), else `ToolGroup.standard`.
  package func enabledGroups(channelID: String) async -> Set<ToolGroup> {
    let access = await library.channelsWovenToolsOrRefused()
    return access.allows(channelID) ? access.groups(for: channelID) : []
  }

  /// Whether `caller` may use the tools of `group`, as `call` and the bridge
  /// decide for them: a caller with neither a session nor a channel is an agent
  /// outside Woven Matter.
  package func allows(_ group: ToolGroup, _ caller: ToolCaller) async -> Bool {
    if let sessionID = caller.sessionID { return await enabledGroups(sessionID: sessionID).contains(group) }
    if let channelID = caller.channelID { return await enabledGroups(channelID: channelID).contains(group) }
    let outside = await outsideAgents(library)
    return outside.isEnabled && outside.groups.contains(group)
  }

  /// The machine whose app the person sent the session's latest message
  /// from, while its host is open.
  package func sendingMachine(of sessionID: String) async -> String? {
    await sessions.openHost(for: sessionID)?.sendingMachine
  }

  package static func allowed(_ tool: WovenTool, _ enabled: Set<ToolGroup>?) -> Bool {
    guard let enabled, !tool.groups.isEmpty else { return true }
    return !tool.groups.isDisjoint(with: enabled)
  }

  private static func groups(_ names: [JSONValue]) -> Set<ToolGroup> {
    Set(names.compactMap { $0.string.flatMap(ToolGroup.init(rawValue:)) })
  }

  /// The tools whose sessions may run with no more permission than the chat session that calls them,
  /// or be given no approval its own mode would ask the person for.
  package static let ceilingTools: Set<String> = ["start_session", "configure_session", "create_scheduled_task", "change_scheduled_task",
                                          "answer_session"]

  /// With `timeout`, an owner that does not answer within it fails the call,
  /// which it may still carry out.
  package func forward(_ call: ToolRequest, to owner: String, timeout: Duration? = nil) async throws -> ToolResult? {
    guard owner != machineID else { return nil }
    let machine = try? await library.machine(owner)
    let name = machine?.name ?? "That machine"
    guard !call.forwarded else {
      throw ToolFailure("This call was forwarded to the wrong machine; \(name) owns it.")
    }
    if machine?.platform.isDevice == true {
      throw ToolFailure(await notOwner(owner, "", library: library).message)
    }
    guard let host else { throw ToolFailure("That is on \(name), which cannot be reached from here.") }
    return try await host.forward(call, to: owner, named: name, timeout: timeout)
  }

  /// Where work in a project runs: `machineID` when given, which must have a folder
  /// in it, else where a new chat in it starts now; and the project's current folder
  /// there. A forwarded call stays on the machine it reached. No `projectID`: the
  /// machine given, default this one, and no folder.
  package func place(_ call: ToolRequest) async throws -> (machineID: String, folderID: String?) {
    let given = call.arguments.optionalString("machineID")
    guard let id = call.arguments.optionalString("projectID") else { return (given ?? machineID, nil) }
    let online = await host?.onlineMachineIDs() ?? []
    guard let project = try await library.project(id, online: online.union([machineID])) else {
      throw ToolFailure("No project \(id).")
    }
    let machine = given ?? (call.forwarded ? machineID : project.preferredMachineID ?? machineID)
    guard let folder = project.current(on: machine) else {
      throw ToolFailure("\(project.name) has no folder on that machine; `list_places` shows its machines.")
    }
    return (machine, folder.id)
  }

  /// How the server's own handlers see a tool's request: a local caller.
  package var localCaller: Caller { Self.localCaller }
  package static let localCaller = Caller(origin: .local, hello: Hello(role: .ui, machine: Machine(id: "woven-tools", name: "Woven tools"),
                                                               appVersion: ""))
}

/// Where a part made before the catalog finds it once it exists.
package final class ToolsLink: Sendable {
  private let tools = Mutex<WovenTools?>(nil)
  package init() {}
  package func attach(_ value: WovenTools) { tools.withLock { $0 = value } }
  package var current: WovenTools? { tools.withLock { $0 } }
}

extension Library {
  /// The setting `channels.wovenTools`. Only when it is unset may every channel use the standard groups:
  /// one that is not an object pauses every channel. Throws when the library cannot be read.
  package func channelsWovenTools() async throws -> ChannelsWovenTools {
    guard let stored = try await setting(channelsWovenToolsSetting) else { return ChannelsWovenTools() }
    return (try? stored.value.decode(ChannelsWovenTools.self)) ?? ChannelsWovenTools(paused: true)
  }

  /// `channelsWovenTools`, with every channel paused when the library cannot be read.
  package func channelsWovenToolsOrRefused() async -> ChannelsWovenTools {
    (try? await channelsWovenTools()) ?? ChannelsWovenTools(paused: true)
  }
}

/// The setting for one machine's outside agents: `{"enabled": Bool, "groups": [name]}`.
package func outsideAgentsKey(_ machineID: String) -> String { "tools.outside.\(machineID)" }

/// Whether this machine answers outside agents, and the groups they may use;
/// until set, off with the standard groups.
package func outsideAgents(_ library: Library) async -> (isEnabled: Bool, groups: Set<ToolGroup>) {
  let value = (try? await library.setting(outsideAgentsKey(library.machineID)))?.value
  let groups = value?["groups"]?.array.map { Set($0.compactMap { $0.string.flatMap(ToolGroup.init(rawValue:)) }) }
  return (value?["enabled"]?.bool == true, groups ?? ToolGroup.standard)
}
