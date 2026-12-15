import Foundation
import Synchronization
import WovenLibrary
import WovenProtocol

/// What a channels runtime asks of the server that runs it: the `host`
/// requests of `bots/src/protocol.ts`, implemented once, here. Each takes the
/// request's `params` and returns its `data`.
struct BotsHostInterface: Sendable {
  let library: Library
  let secrets: Secrets
  let tenure: BotsTenure
  /// The channels a move brings here, before the switch.
  let receiving: BotsReceiving
  /// Where the visual replies of chats that came with a channel are fetched from.
  let peers: PeerSync
  /// The Woven MCP, once the server has made it.
  let tools = ToolsLink()
  /// The MCP gateway's servers, which every channel gets.
  let gateway = GatewayBotsLink()
  /// Runs a request about a channel on its machine (`BotsHost.call`).
  let route = BotsRouteLink()
  /// Titles a channel's thread as every chat is titled.
  let titles = BotsTitlesLink()

  /// This machine.
  private var host: String { library.machineID }

  func handle(_ method: String, _ params: JSONValue) async throws -> JSONValue {
    switch method {
    case "credentials":
      guard let provider = params["provider"]?.string else { throw RuntimeError.failed("credentials needs a provider.") }
      return try await credentials(provider)
    case "credentials.update":
      // A subscription the runtime renewed: kept as Pi Durable's renewals are.
      guard let provider = params["provider"]?.string, PiDurableRuntime.subscriptions.contains(provider),
            let credential = params["credential"], credential != .null else {
        throw RuntimeError.failed("credentials.update needs a subscription provider and its credential.")
      }
      try await secrets.setSubscription(provider, credential)
      return .object([:])
    case "tools.access":
      guard let botID = params["botId"]?.string else { throw RuntimeError.failed("tools.access needs a botId.") }
      return .object(["allowed": .bool(await library.botsWovenToolsOrRefused().allows(botID))])
    case "tools.list":
      // Asked again on every connection and when `bots.wovenTools` changes (`tools.refresh`),
      // so a changed setting applies then. The groups the bot may not use are left out. A
      // setting that cannot be read now fails the ask, so the bot drops its tools and asks again.
      guard let botID = params["botId"]?.string else { throw RuntimeError.failed("tools.list needs a botId.") }
      let access = try await library.botsWovenTools()
      guard access.allows(botID), let tools = tools.current else { return .object(["allowed": .bool(false)]) }
      return .object(["allowed": .bool(true), "tools": .array(tools.listing(forBots: true, enabled: access.groups(for: botID))),
                      "instructions": .string(WovenInstructions.forBots)])
    case "tools.call":
      guard let botID = params["botId"]?.string, let name = params["name"]?.string else {
        throw RuntimeError.failed("tools.call needs a botId and a name.")
      }
      // One read decides both whether the bot may call and which groups it may use.
      let access = await library.botsWovenToolsOrRefused()
      guard access.allows(botID), let tools = tools.current else {
        return try JSONValue(encoding: ToolResult.error("Woven tools are turned off for this channel in Settings."))
      }
      let conversation = try params["conversation"]?.decode(BotConversation.self)
      // `fromMachine`: the machine whose app the person sent the message the bot's turn answers from.
      let caller = ToolCaller(machineID: host, botID: botID, botConversation: conversation,
                              fromMachine: params["fromMachine"]?.string)
      // A file the bot hands back (`send_file`), read by the runtime from the bot's files.
      let file = params["file"].flatMap { file in
        file["path"]?.string.flatMap { path in file["data"]?.string.flatMap { Data(base64Encoded: $0) }.map { BotFile(path: path, data: $0) } }
      }
      return try JSONValue(encoding: await tools.call(name, arguments: params["arguments"] ?? .object([:]), caller: caller,
                                                      botGroups: access.groups(for: botID), botFile: file))
    case "gateway.list":
      guard let gateway = gateway.current else { return .object(["servers": .array([]), "incomplete": .bool(true)]) }
      return await gateway.list()
    case "gateway.call":
      guard let server = params["server"]?.string, let name = params["name"]?.string else {
        throw RuntimeError.failed("gateway.call needs a server and a name.")
      }
      guard let gateway = gateway.current else { throw RuntimeError.failed("The MCP gateway is not ready yet.") }
      return await gateway.call(server: server, name: name, arguments: params["arguments"] ?? .object([:]))
    case "content.file":
      // An image attached to a message, for the model that is to see it. The runtime
      // never names a path: only a digest, which the content store checks.
      guard let digest = params["digest"]?.string else { throw RuntimeError.failed("content.file needs a digest.") }
      if try await library.contentFile(digest) == nil { _ = await peers.fetchContent(digest) }
      guard let file = try await library.contentFile(digest) else {
        throw RuntimeError.failed("That attachment is not on this machine.")
      }
      return .object(["path": .string(file.path)])
    case "mirror.checkpoints":
      var bots: [String: JSONValue] = [:]
      for (key, entry) in try await library.botCheckpoints() where key.hasPrefix("bot:") {
        bots[String(key.dropFirst(4))] = .integer(entry)
      }
      return .object(["bots": .object(bots)])
    case "mirror.bot":
      let push = try params.decode(MirrorBot.self)
      let botID = push.bot.id
      let moving = receiving.contains(botID)
      // A late push for a channel that has moved on is not this machine's to save.
      if !moving, let owner = try await library.botHost(botID), owner != host { return .object([:]) }
      var mirror = BotsMirrorMapping.bot(push, host: tenure.sessions(botID))
      // Before a move's switch the channel's row still names the machine it comes from.
      if moving { mirror.bot = nil }
      try await library.saveBotMirror(mirror)
      // The move was given back while this was saved: nothing of it stays.
      if moving, !receiving.contains(botID), try await library.botHost(botID) != host {
        try await library.removeBotChats(botID)
        return .object([:])
      }
      fetchMissing(push.items.compactMap(\.visualReply?.digest) + push.items.flatMap { $0.attachments ?? [] }.map(\.digest))
      return .object([:])
    case "mirror.purge":
      guard let botID = params["botId"]?.string else { throw RuntimeError.failed("mirror.purge needs a botId.") }
      // Only a channel this machine runs: one that moved away lives on there.
      if let owner = try await library.botHost(botID), owner != host { return .object([:]) }
      try await library.purgeBot(botID)
      return .object([:])
    case "settings.write":
      guard let settings = params["settings"], settings.objectValue != nil else {
        throw RuntimeError.failed("settings.write needs the settings.")
      }
      _ = try await library.setSetting(botsSettingsSetting, to: settings)
      return .object([:])
    case "layout.carry":
      // An earlier release's groups and order, unless the library has a layout already.
      if try await library.setting(botsLayoutSetting) == nil {
        let layout = try params.decode(BotsLayout.self)
        _ = try await library.setSetting(botsLayoutSetting, to: try JSONValue(encoding: layout))
      }
      return .object([:])
    case "channels.list":
      let names = Dictionary(try await library.machines().map { ($0.id, $0.name) }, uniquingKeysWith: { first, _ in first })
      let channels = try await library.savedBots().bots.filter { !$0.trashed }.map { bot -> JSONValue in
        .object(["id": .string(bot.id), "name": .string(bot.name),
                 "machine": .string(names[bot.hostMachineID] ?? bot.hostMachineID),
                 "here": .bool(bot.hostMachineID == host)])
      }
      return .object(["channels": .array(channels)])
    case "channels.call":
      guard let request = params["request"], request.objectValue != nil else {
        throw RuntimeError.failed("channels.call needs a request.")
      }
      return try await route.call(request)
    case "titles.generate":
      guard let text = params["text"]?.string else { throw RuntimeError.failed("titles.generate needs the text.") }
      return .object((await titles.title(for: text)).map { ["title": .string($0)] } ?? [:])
    default:
      throw RuntimeError.failed("Woven Matter does not offer \(method).")
    }
  }

  /// After a transfer the visual replies and attached images of the chats are
  /// still on the old host: fetched now, so this host holds them before the old one goes away.
  private func fetchMissing(_ digests: [String]) {
    guard !digests.isEmpty else { return }
    Task { [library, peers] in
      for digest in digests where (try? await library.hasContent(digest)) == false { _ = await peers.fetchContent(digest) }
    }
  }

  /// One provider's credential in Pi Durable's shape, or null. `web-search`
  /// is the search provider chosen in Pi Durable's settings (else the first
  /// with a key), with its key.
  private func credentials(_ provider: String) async throws -> JSONValue {
    let all = await secrets.piCredentials(subscriptions: PiDurableRuntime.subscriptions)
    guard provider == "web-search" else { return .object(["credential": all[provider] ?? .null]) }
    let preferred = await secrets.piSettings()["searchProvider"]?.string
    let order = ["exa", "brave", "firecrawl"]
    let candidates = (preferred.map { [$0] } ?? []) + order.filter { $0 != preferred }
    guard let chosen = candidates.first(where: { order.contains($0) && all[$0] != nil }) else {
      return .object(["credential": .null])
    }
    return .object(["credential": all[chosen] ?? .null, "searchProvider": .string(chosen)])
  }
}

extension Library {
  /// The setting `bots.wovenTools`. Only when it is unset may every bot use the standard groups:
  /// one that is not an object pauses every bot. Throws when the library cannot be read.
  func botsWovenTools() async throws -> BotsWovenTools {
    guard let stored = try await setting(botsWovenToolsSetting) else { return BotsWovenTools() }
    return (try? stored.value.decode(BotsWovenTools.self)) ?? BotsWovenTools(paused: true)
  }

  /// `botsWovenTools`, with every bot paused when the library cannot be read.
  func botsWovenToolsOrRefused() async -> BotsWovenTools {
    (try? await botsWovenTools()) ?? BotsWovenTools(paused: true)
  }
}

// MARK: The runtime's mirror pushes

struct MirrorBot: Decodable, Sendable {
  struct Bot: Decodable, Sendable {
    var id: String
    var name: String
    var deleted: Bool
    var createdAt: String
  }

  struct Conversation: Decodable, Sendable {
    var conversationId: Int
    var kind: String
    var parentConversationId: Int?
    var title: String?
    var pinned: Bool?
    var createdAt: String
  }

  struct Item: Decodable, Sendable {
    struct Tool: Decodable, Sendable {
      var name: String
      var input: String
      var output: String?
      var failed: Bool
    }

    var key: String
    var conversationId: Int
    var createdAt: Double
    var kind: String
    var text: String?
    var tool: Tool?
    /// A visual reply the bot published with `render_html`.
    var visualReply: VisualReply?
    /// A message an agent session sent (`message_channel`).
    var from: From?
    /// The images the person attached to their message, or the file the bot handed back (`send_file`).
    var attachments: [Attachment]?

    struct From: Decodable, Sendable {
      var name: String
      var sessionId: String
    }
  }

  var bot: Bot
  var conversations: [Conversation]
  var items: [Item]
  var upTo: Int64
}

/// Each channel's stint on this machine, in `D/bots-runtime/stints.json`:
/// part of the session ids its chats are saved under. A channel that comes
/// back after a move gets a new one, so it never meets the sessions this
/// machine deleted when it left (a deletion is final). A channel without one
/// uses the machine's (`D/bots-runtime/tenure`), which all the channels of an
/// earlier release share.
final class BotsTenure: Sendable {
  let folder: URL
  let machineID: String
  private let stints = Mutex<[String: String]?>(nil)
  private let shared = Mutex<String?>(nil)

  init(folder: URL, machineID: String) {
    self.folder = folder
    self.machineID = machineID
  }

  private var file: URL { folder.appendingPathComponent("stints.json") }
  private var sharedFile: URL { folder.appendingPathComponent("tenure") }

  /// What the session ids of `botID`'s chats start with here: this machine and the channel's stint.
  func sessions(_ botID: String) -> String {
    machineID + ":" + (loaded()[botID] ?? machineStint)
  }

  /// The channel arrives: a new stint.
  func begin(_ botID: String) {
    change { $0[botID] = String(UUID().uuidString.lowercased().prefix(8)) }
  }

  /// The channel left (or never arrived).
  func end(_ botID: String) {
    change { $0[botID] = nil }
  }

  private var machineStint: String {
    shared.withLock { value in
      if let value { return value }
      let stored = (try? String(contentsOf: sharedFile, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines)
      let id = stored.flatMap { $0.isEmpty ? nil : $0 } ?? String(UUID().uuidString.lowercased().prefix(8))
      if stored != id { save(Data(id.utf8), to: sharedFile) }
      value = id
      return id
    }
  }

  private func loaded() -> [String: String] {
    stints.withLock { value in
      if let value { return value }
      let read = (try? Data(contentsOf: file)).flatMap { try? JSONDecoder().decode([String: String].self, from: $0) } ?? [:]
      value = read
      return read
    }
  }

  private func change(_ body: (inout [String: String]) -> Void) {
    var current = loaded()
    body(&current)
    stints.withLock { value in
      value = current
      if let data = try? JSONEncoder().encode(current) { save(data, to: file) }
    }
  }

  private func save(_ data: Data, to url: URL) {
    try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    try? data.write(to: url, options: .atomic)
  }
}

/// The channels a move brings to this machine, before the switch.
final class BotsReceiving: Sendable {
  private let ids = Mutex<Set<String>>([])
  func add(_ botID: String) { _ = ids.withLock { $0.insert(botID) } }
  func remove(_ botID: String) { _ = ids.withLock { $0.remove(botID) } }
  func contains(_ botID: String) -> Bool { ids.withLock { $0.contains(botID) } }
}

/// `Titles.title(for:)`, for a channel's thread.
final class BotsTitlesLink: Sendable {
  typealias Make = @Sendable (String) async -> String?
  private let make = Mutex<Make?>(nil)
  func attach(_ value: @escaping Make) { make.withLock { $0 = value } }
  func title(for text: String) async -> String? { await make.withLock { $0 }?(text) }
}

/// `BotsHost.call`, for a runtime's request about a channel on another machine.
final class BotsRouteLink: Sendable {
  typealias Route = @Sendable (JSONValue) async throws -> JSONValue
  private let route = Mutex<Route?>(nil)
  func attach(_ value: @escaping Route) { route.withLock { $0 = value } }
  func call(_ request: JSONValue) async throws -> JSONValue {
    guard let route = route.withLock({ $0 }) else { throw RuntimeError.failed("The server is not ready yet.") }
    return try await route(request)
  }
}

/// The contract's mapping of a push to the library's sessions and items.
/// `host` is the session prefix: the machine and the channel's stint there.
enum BotsMirrorMapping {
  static func botSession(host: String, botID: String, conversationID: Int) -> String {
    "bot:\(host):\(botID):\(conversationID)"
  }

  static func bot(_ push: MirrorBot, host: String) -> BotMirror {
    let bot = push.bot
    let chats = push.conversations.map { conversation in
      let thread = conversation.kind == "thread"
      return BotMirror.Chat(
        sessionID: botSession(host: host, botID: bot.id, conversationID: conversation.conversationId), botID: bot.id,
        conversationID: conversation.conversationId, kind: thread ? .thread : .main,
        parentConversationID: conversation.parentConversationId,
        title: thread ? (conversation.title.flatMap { $0.isEmpty ? nil : $0 } ?? "Untitled thread") : bot.name,
        pinned: conversation.pinned ?? false, createdAt: date(conversation.createdAt))
    }
    let items = push.items.map { item in
      let session = botSession(host: host, botID: bot.id, conversationID: item.conversationId)
      return BotMirror.Item(id: "\(session):\(item.key)", sessionID: session, content: content(item),
                            author: item.from.map { ItemAuthor(botID: nil, name: $0.name, sessionID: $0.sessionId) },
                            createdAt: Date(timeIntervalSince1970: item.createdAt / 1000))
    }
    return BotMirror(
      bot: BotMirror.Bot(id: bot.id, name: bot.name, trashed: bot.deleted, createdAt: date(bot.createdAt)),
      chats: chats, items: items, checkpoint: "bot:" + bot.id, upTo: push.upTo)
  }

  private static func content(_ item: MirrorBot.Item) -> ItemContent {
    if item.kind == "visualReply", let reply = item.visualReply { return .visualReply(reply) }
    switch item.kind {
    case "user": return .userMessage(text: item.text ?? "", attachments: item.attachments ?? [])
    case "assistant": return .assistantMessage(text: item.text ?? "", attachments: item.attachments ?? [])
    // Saved as sessions save the model's reasoning, and calls capped as theirs are.
    case "thinking":
      return .toolCall(ToolCall(name: "thinking", input: "", output: item.text ?? "", title: "Thinking", kind: .thinking))
    case "tool":
      let tool = item.tool ?? MirrorBot.Item.Tool(name: "tool", input: "", output: nil, failed: false)
      return .toolCall(ToolOutput.capped(VisualReplies.withoutVisualReply(ToolCall(
        name: tool.name, input: tool.input, output: tool.output, failed: tool.failed,
        kind: tool.name.lowercased() == "bash" ? .execute : OpenCodeProjection.kind(tool.name)))))
    case "stopped": return .notice(Notice(kind: .interrupted, text: "Stopped."))
    default: return .notice(Notice(kind: .failure, text: item.text ?? "Something went wrong."))
    }
  }

  private static func date(_ text: String) -> Date {
    let fractional = ISO8601DateFormatter()
    fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    return fractional.date(from: text) ?? ISO8601DateFormatter().date(from: text) ?? Date()
  }
}
