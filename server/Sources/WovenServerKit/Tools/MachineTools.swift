import Foundation
import WovenLibrary
import WovenProtocol

/// The Woven tools on a machine: forwarding to the other machines' servers,
/// their run states, and what this machine's own tools reach: its
/// databases, its channels and the UI on this Mac.
struct MachineToolsHost: ToolsHost {
  let peers: PeerSync
  let databaseList: Databases
  let channels: ChannelsHost
  let ui: UIToolBroker
  let background: BackgroundBrowsers
  let gateway: GatewayStore
  let privateFiles: URL
  var pullRequests: PullRequestWatcher? = nil

  func callChannel(_ request: JSONValue) async throws -> JSONValue {
    try await channels.call(request, caller: WovenTools.localCaller)
  }

  func forward(_ call: ToolRequest, to owner: String, named name: String, timeout: Duration?) async throws -> ToolResult {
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

  func runStates(of machineIDs: Set<String>) async -> [String: [String: SessionRunState]] {
    var result: [String: [String: SessionRunState]] = [:]
    for (id, client) in await peers.linked() where machineIDs.contains(id) {
      let asked = await firstOf(seconds: 5, or: [SessionRunState]?.none) {
        guard let subscription = try? await client.subscribe(SubscribeRunStates()) else { return nil }
        try? await client.unsubscribe(subscription.id)
        return subscription.reply
      }
      if let asked { result[id] = Dictionary(asked.map { ($0.sessionID, $0) }, uniquingKeysWith: { first, _ in first }) }
    }
    return result
  }

  func databases() async throws -> [Database] {
    try await databaseList.list()
  }

  func onlineMachineIDs() async -> Set<String> {
    await peers.onlineMachineIDs()
  }
}

extension ToolRequest {
  /// What this machine adds, for the tools only a machine has.
  var machine: MachineToolsHost {
    get throws {
      guard let host = tools.host as? MachineToolsHost else { throw ToolFailure("Only a machine's server has this tool.") }
      return host
    }
  }
}

extension WovenTools {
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
    guard let host = host as? MachineToolsHost else { return nil }
    let ui = host.ui, peers = host.peers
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
}

func registerTools(_ router: inout Router, tools: WovenTools, ui: UIToolBroker) {
  router.on(CallTool.self) { request, caller in
    guard caller.hello.role == .server else { throw ProtocolError(.refused, "Only another machine's server calls tools here.") }
    return await tools.call(request.name, arguments: request.arguments, caller: request.caller, forwarded: true)
  }
  router.subscription(SubscribeUITools.self) { _, caller in
    guard case .local = caller.origin, caller.hello.role == .ui else {
      throw ProtocolError(.refused, "Only the UI on this Mac carries out its browser and computer tools.")
    }
    return (Done(), ui.subscribe().throwing)
  }
  router.on(AnswerUITool.self) { request, caller in
    guard case .local = caller.origin else { throw ProtocolError(.refused, "Only the UI on this Mac answers these.") }
    ui.answer(request.id, request.result)
    return Done()
  }
  router.on(BrowserWindowStatus.self) { _, caller in
    guard caller.hello.role == .server else { throw ProtocolError(.refused, "Only another machine's server asks this.") }
    return ui.browserWindow
  }
  router.on(UpdateApp.self) { _, _ in
    guard MachinePlatform.current == .mac else {
      throw ProtocolError(.badRequest, "A Linux machine's server is updated from a Mac, over SSH.")
    }
    try await ui.updateApp()
    return Done()
  }
}
