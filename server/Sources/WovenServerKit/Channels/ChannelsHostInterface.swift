import Foundation
import Synchronization
import WovenLibrary
import WovenProtocol

/// What a channels runtime asks of the server that runs it: the `host`
/// requests of `channels/src/protocol.ts`, implemented once, here. Each takes the
/// request's `params` and returns its `data`.
struct ChannelsHostInterface: Sendable {
  let library: Library
  let secrets: Secrets
  let tenure: ChannelsTenure
  /// The channels a move brings here, before the switch.
  let receiving: ChannelsReceiving
  /// Where the visual replies of chats that came with a channel are fetched from.
  let peers: PeerSync
  /// The Woven MCP, once the server has made it.
  let tools = ToolsLink()
  /// The MCP gateway's servers, which every channel gets.
  let gateway = GatewayChannelsLink()
  /// Runs a request about a channel on its machine (`ChannelsHost.call`).
  let route = ChannelsRouteLink()
  /// Titles a channel's thread as every chat is titled.
  let titles = ChannelsTitlesLink()

  /// This machine.
  private var host: String { library.machineID }

  /// `turn`: for a `request_secret` call, the channel turn it came in (`ChannelSecretCards.turn`).
  func handle(_ method: String, _ params: JSONValue, turn: UUID? = nil) async throws -> JSONValue {
    switch method {
    case "credentials":
      guard let provider = params["provider"]?.string else { throw RuntimeError.failed("credentials needs a provider.") }
      return try await credentials(provider)
    case "localServers":
      // This machine's local model servers, as Pi Durable gets them; their keys come with `credentials`.
      return .object(["servers": await secrets.piLocalServers()])
    case "tools.list":
      // Asked again on every connection and when `channels.wovenTools` changes (`tools.refresh`),
      // so a changed setting applies then. The groups the channel may not use are left out. A
      // setting that cannot be read now fails the ask, so the channel drops its tools and asks again.
      guard let channelID = params["channelId"]?.string else { throw RuntimeError.failed("tools.list needs a channelId.") }
      let access = try await library.channelsWovenTools()
      guard access.allows(channelID), let tools = tools.current else { return .object(["allowed": .bool(false)]) }
      return .object(["allowed": .bool(true), "tools": .array(tools.listing(forChannels: true, enabled: access.groups(for: channelID))),
                      "instructions": .string(WovenInstructions.forChannels)])
    case "tools.call":
      guard let channelID = params["channelId"]?.string, let name = params["name"]?.string else {
        throw RuntimeError.failed("tools.call needs a channelId and a name.")
      }
      // One read decides both whether the channel may call and which groups it may use.
      let access = await library.channelsWovenToolsOrRefused()
      guard access.allows(channelID), let tools = tools.current else {
        return try JSONValue(encoding: ToolResult.error("Woven tools are turned off for this channel in Settings."))
      }
      let conversation = try params["conversation"]?.decode(ChannelConversation.self)
      // `fromMachine`: the machine whose app the person sent the message the channel's turn answers from.
      let caller = ToolCaller(machineID: host, channelID: channelID, channelConversation: conversation,
                              fromMachine: params["fromMachine"]?.string)
      // A file the channel hands back (`send_file`), read by the runtime from the channel's files.
      let file = params["file"].flatMap { file in
        file["path"]?.string.flatMap { path in file["data"]?.string.flatMap { Data(base64Encoded: $0) }.map { ChannelFile(path: path, data: $0) } }
      }
      return try JSONValue(encoding: await tools.call(name, arguments: params["arguments"] ?? .object([:]), caller: caller,
                                                      channelGroups: access.groups(for: channelID), channelFile: file, channelTurn: turn))
    case "turn.ended":
      // `ChannelsHost` ended it as it came, in the order of the runtime's messages.
      return .object([:])
    case "sessions.owed":
      guard let channelID = params["channelId"]?.string, let conversationID = params["conversationId"]?.int else {
        throw RuntimeError.failed("sessions.owed needs a channelId and a conversationId.")
      }
      return .object(["owed": .bool(try await library.channelChatAwaitsReport(channelID: channelID, conversationID: conversationID))])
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
      // A file attached to a message, for the model that is to have it. The runtime
      // never names a path: only a digest, which the content store checks.
      guard let digest = params["digest"]?.string else { throw RuntimeError.failed("content.file needs a digest.") }
      if try await library.contentFile(digest) == nil { _ = await peers.fetchContent(digest) }
      guard let file = try await library.contentFile(digest) else {
        throw RuntimeError.failed("That attachment is not on this machine.")
      }
      return .object(["path": .string(file.path)])
    case "mirror.checkpoints":
      var channels: [String: JSONValue] = [:]
      for (key, entry) in try await library.channelCheckpoints() where key.hasPrefix("channel:") {
        channels[String(key.dropFirst("channel:".count))] = .integer(entry)
      }
      return .object(["channels": .object(channels)])
    case "mirror.channel":
      let push = try params.decode(MirrorChannel.self)
      let channelID = push.channel.id
      // Its copy here could not be removed yet. This library may not know its machine.
      // Read once: a move given back between two reads would be neither.
      let step = receiving.step(channelID)
      if step == .gaveBack { return .object([:]) }
      let moving = step == .receiving
      // A late push for a channel that has moved on is not this machine's to save.
      if !moving, let owner = try await library.channelHost(channelID), owner != host { return .object([:]) }
      var mirror = ChannelsMirrorMapping.channel(push, host: tenure.sessions(channelID))
      // Before a move's switch the channel's row still names the machine it comes from.
      if moving { mirror.channel = nil }
      try await library.saveChannelMirror(mirror)
      // The move was given back while this was saved: nothing of it stays.
      if moving, !receiving.contains(channelID), try await library.channelHost(channelID) != host {
        try await library.removeChannelChats(channelID)
        return .object([:])
      }
      fetchMissing(push.items.compactMap(\.visualReply?.digest) + push.items.flatMap { $0.attachments ?? [] }.map(\.digest))
      return .object([:])
    case "mirror.purge":
      guard let channelID = params["channelId"]?.string else { throw RuntimeError.failed("mirror.purge needs a channelId.") }
      // Only a channel this machine runs: one that moved away lives on there.
      if let owner = try await library.channelHost(channelID), owner != host { return .object([:]) }
      try await library.purgeChannel(channelID)
      return .object([:])
    case "settings.write":
      guard let settings = params["settings"], settings.objectValue != nil else {
        throw RuntimeError.failed("settings.write needs the settings.")
      }
      // Only over what the runtime made its change on: else it makes it again on what is stored now.
      let stored = try await library.setSetting(channelsSettingsSetting, to: settings, replacing: params["replacing"] ?? .null)
      return .object(["settings": stored.value])
    case "layout.carry":
      // An earlier release's groups and order, unless the library has a layout already.
      if try await library.setting(channelsLayoutSetting) == nil {
        let layout = try params.decode(ChannelsLayout.self)
        _ = try await library.setSetting(channelsLayoutSetting, to: try JSONValue(encoding: layout))
      }
      return .object([:])
    case "channels.list":
      let names = Dictionary(try await library.machines().map { ($0.id, $0.name) }, uniquingKeysWith: { first, _ in first })
      let channels = try await library.savedChannels().channels.filter { !$0.trashed }.map { channel -> JSONValue in
        .object(["id": .string(channel.id), "name": .string(channel.name),
                 "machine": .string(names[channel.hostMachineID] ?? channel.hostMachineID),
                 "here": .bool(channel.hostMachineID == host)])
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

  /// After a move the visual replies and attached files of the chats are
  /// still on the old machine: fetched now, so this one holds them before the old one removes its copy.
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
    let all = await secrets.piCredentials(for: provider)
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

// MARK: The runtime's mirror pushes

struct MirrorChannel: Decodable, Sendable {
  struct Channel: Decodable, Sendable {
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
    /// A visual reply the channel published with `render_html`.
    var visualReply: VisualReply?
    /// A session the channel started, as a chat's own notice of it.
    var session: Notice?
    /// Who sent a user message, when not the person.
    var from: ChannelsWire.MessageSender?
    var steering: Bool?
    /// The files the person attached to their message, or the file the channel handed back (`send_file`).
    var attachments: [Attachment]?
  }

  var channel: Channel
  var conversations: [Conversation]
  struct DeletedThread: Decodable, Sendable {
    var conversationId: Int
    /// Unix milliseconds.
    var deletedAt: Double
  }

  /// Every thread deleted so far; left out while this connection has had the same list.
  var deletedThreads: [DeletedThread]?
  var items: [Item]
  var upTo: Int64
}

/// Each channel's stint on this machine, in `D/channels-runtime/stints.json`:
/// part of the session ids its chats are saved under. A channel that comes
/// back after a move gets a new one, so it never meets the sessions this
/// machine deleted when it left (a deletion is final). A channel without one
/// uses the machine's (`D/channels-runtime/tenure`), which all the channels of an
/// earlier release share.
final class ChannelsTenure: Sendable {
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

  /// What the session ids of `channelID`'s chats start with here: this machine and the channel's stint.
  func sessions(_ channelID: String) -> String {
    machineID + ":" + (loaded()[channelID] ?? machineStint)
  }

  /// The channel arrives: a new stint.
  func begin(_ channelID: String) {
    change { $0[channelID] = String(UUID().uuidString.lowercased().prefix(8)) }
  }

  /// The channel left (or never arrived).
  func end(_ channelID: String) {
    change { $0[channelID] = nil }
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

/// The channels a move brings to this machine, before the switch, and those it gave back.
final class ChannelsReceiving: Sendable {
  enum Step { case receiving, gaveBack }
  private let steps = Mutex<[String: Step]>([:])
  func add(_ channelID: String) { steps.withLock { $0[channelID] = .receiving } }
  func remove(_ channelID: String) { steps.withLock { $0[channelID] = nil } }
  func giveBack(_ channelID: String) { steps.withLock { $0[channelID] = .gaveBack } }
  func step(_ channelID: String) -> Step? { steps.withLock { $0[channelID] } }
  func contains(_ channelID: String) -> Bool { step(channelID) == .receiving }
}

/// `Titles.title(for:)`, for a channel's thread.
final class ChannelsTitlesLink: Sendable {
  typealias Make = @Sendable (String) async -> String?
  private let make = Mutex<Make?>(nil)
  func attach(_ value: @escaping Make) { make.withLock { $0 = value } }
  func title(for text: String) async -> String? { await make.withLock { $0 }?(text) }
}

/// `ChannelsHost.call`, for a runtime's request about a channel on another machine.
final class ChannelsRouteLink: Sendable {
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
enum ChannelsMirrorMapping {
  static func channelSession(host: String, channelID: String, conversationID: Int) -> String {
    "channel:\(host):\(channelID):\(conversationID)"
  }

  static func channel(_ push: MirrorChannel, host: String) -> ChannelMirror {
    let channel = push.channel
    let chats = push.conversations.map { conversation in
      let thread = conversation.kind == "thread"
      return ChannelMirror.Chat(
        sessionID: channelSession(host: host, channelID: channel.id, conversationID: conversation.conversationId), channelID: channel.id,
        conversationID: conversation.conversationId, kind: thread ? .thread : .main,
        parentConversationID: conversation.parentConversationId,
        title: thread ? (conversation.title.flatMap { $0.isEmpty ? nil : $0 } ?? "Untitled thread") : channel.name,
        pinned: conversation.pinned ?? false, createdAt: date(conversation.createdAt))
    }
    let items = push.items.map { item in
      let session = channelSession(host: host, channelID: channel.id, conversationID: item.conversationId)
      return ChannelMirror.Item(id: "\(session):\(item.key)", sessionID: session, content: content(item),
                            author: item.from.map {
                              ItemAuthor(channelID: $0.channelId, name: $0.name, sessionID: $0.sessionId,
                                         source: $0.source.flatMap(ItemSource.init(rawValue:)),
                                         channelConversation: $0.conversationId.map { ChannelConversation(id: $0) },
                                         outcome: $0.outcome.flatMap(SubagentMark.Outcome.init(rawValue:)))
                            },
                            createdAt: Date(timeIntervalSince1970: item.createdAt / 1000))
    }
    return ChannelMirror(
      channel: ChannelMirror.Channel(id: channel.id, name: channel.name, trashed: channel.deleted, createdAt: date(channel.createdAt)),
      chats: chats,
      deletedThreads: (push.deletedThreads ?? []).map { thread in
        ChannelMirror.DeletedThread(channelID: channel.id, conversationID: thread.conversationId,
                                    deletedAt: Date(timeIntervalSince1970: thread.deletedAt / 1000))
      },
      items: items, checkpoint: "channel:" + channel.id, upTo: push.upTo)
  }

  private static func content(_ item: MirrorChannel.Item) -> ItemContent {
    if item.kind == "visualReply", let reply = item.visualReply { return .visualReply(reply) }
    if item.kind == "session", let notice = item.session { return .notice(notice) }
    switch item.kind {
    case "user": return .userMessage(text: item.text ?? "", attachments: item.attachments ?? [], steering: item.steering == true)
    case "assistant": return .assistantMessage(text: item.text ?? "", attachments: item.attachments ?? [])
    // Saved as sessions save the model's reasoning, and calls capped as theirs are.
    case "thinking":
      return .toolCall(ToolCall(name: "thinking", input: "", output: item.text ?? "", title: "Thinking", kind: .thinking))
    case "tool":
      let tool = item.tool ?? MirrorChannel.Item.Tool(name: "tool", input: "", output: nil, failed: false)
      return .toolCall(ToolOutput.capped(VisualReplies.withoutVisualReply(ToolCall(
        name: tool.name, input: tool.input, output: tool.output, failed: tool.failed,
        kind: tool.name.lowercased() == "bash" ? .execute : OpenCodeProjection.kind(tool.name)))))
    case "stopped": return .notice(Notice(kind: .interrupted, text: "Stopped."))
    // With the goal as its author (`from`), so a pause is not taken for a stop.
    case "goalMet": return .notice(Notice(kind: .goalMet, text: item.text ?? ""))
    case "goalPaused": return .notice(Notice(kind: .interrupted, text: item.text ?? ""))
    case "ended": return .notice(Notice(kind: .turnEnded, text: ""))
    default: return .notice(Notice(kind: .failure, text: item.text ?? "Something went wrong."))
    }
  }

  private static func date(_ text: String) -> Date {
    let fractional = ISO8601DateFormatter()
    fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    return fractional.date(from: text) ?? ISO8601DateFormatter().date(from: text) ?? Date()
  }
}
