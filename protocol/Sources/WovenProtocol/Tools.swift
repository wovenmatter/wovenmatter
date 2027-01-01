import Foundation

// The Woven MCP on the wire: a tool call one server carries out for another,
// and the browser and computer-use calls a Mac's server asks its UI to do.
// The catalog itself is defined once, in the server.

/// One piece of a tool's result, as MCP has it.
public enum ToolContent: Codable, Sendable, Hashable {
  case text(String)
  /// Base64 data.
  case image(data: String, mimeType: String)

  private enum Key: String, CodingKey { case type, text, data, mimeType }

  public init(from decoder: any Decoder) throws {
    let container = try decoder.container(keyedBy: Key.self)
    switch try container.decode(String.self, forKey: .type) {
    case "image":
      self = .image(data: try container.decode(String.self, forKey: .data),
                    mimeType: try container.decode(String.self, forKey: .mimeType))
    default:
      self = .text(try container.decodeIfPresent(String.self, forKey: .text) ?? "")
    }
  }

  public func encode(to encoder: any Encoder) throws {
    var container = encoder.container(keyedBy: Key.self)
    switch self {
    case .text(let text):
      try container.encode("text", forKey: .type)
      try container.encode(text, forKey: .text)
    case .image(let data, let mimeType):
      try container.encode("image", forKey: .type)
      try container.encode(data, forKey: .data)
      try container.encode(mimeType, forKey: .mimeType)
    }
  }
}

/// What a tool returns. `isError` results are for the agent to read and act on.
/// A success also carries its value as `structuredContent`, one JSON object
/// that its tool's output schema describes, and the same JSON as its text
/// (MCP's structured results). A failure is its text alone.
public struct ToolResult: Codable, Sendable, Hashable {
  public var content: [ToolContent]
  public var isError: Bool
  /// MCP's `structuredContent`: what a script gets from the call.
  public var structuredContent: JSONValue?
  /// MCP's `_meta`: what the agent is not shown. `render_html` gives the visual
  /// reply it published as `wovenVisualReply` (a `VisualReply`), and `start_session` the session
  /// a channel started as `wovenSession` (a `Notice`), for the channels runtime's chat.
  public var meta: JSONValue?

  private enum CodingKeys: String, CodingKey {
    case content, isError, structuredContent
    case meta = "_meta"
  }

  public init(content: [ToolContent], isError: Bool = false, structuredContent: JSONValue? = nil, meta: JSONValue? = nil) {
    self.content = content
    self.isError = isError
    self.structuredContent = structuredContent
    self.meta = meta
  }

  /// A success whose value is `value`, given also as its one text block, in
  /// compact JSON, with `images` after it.
  public static func structured(_ value: JSONValue, images: [ToolContent] = [], meta: JSONValue? = nil) -> ToolResult {
    let text = (try? Wire.encoder.encode(value)).map { String(decoding: $0, as: UTF8.self) } ?? "{}"
    return ToolResult(content: [.text(text)] + images, structuredContent: value, meta: meta)
  }

  public static func text(_ text: String) -> ToolResult { ToolResult(content: [.text(text)]) }
  public static func error(_ text: String) -> ToolResult { ToolResult(content: [.text(text)], isError: true) }

  /// Its text blocks, one per line.
  public var textContent: String {
    content.compactMap { if case .text(let text) = $0 { text } else { nil } }.joined(separator: "\n")
  }
}

/// Who calls a Woven tool: a session, or a channel, on a machine.
public struct ToolCaller: Codable, Sendable, Hashable {
  public var machineID: String
  public var sessionID: String?
  public var channelID: String?
  public var channelConversation: ChannelConversation?
  /// The machine whose app the person sent the message from that the
  /// caller's turn answers, when the person sent one: its window takes the
  /// turn's browser calls.
  public var fromMachine: String?
  /// For a chat session, the permission mode it runs with now, by its
  /// runtime's id, and that mode's rank (how much it lets through without the
  /// person, 0 to 3): the ceiling of the sessions it starts or changes. Set
  /// by its own server before a call goes to another machine's.
  public var permission: String?
  public var permissionRank: Int?
  /// For a chat session, the Woven tool groups it may use now: the most the
  /// sessions it starts may use. Set by its own server with `permission`.
  public var toolGroups: Set<ToolGroup>?
  /// For a channel: the session of its chat it speaks in, which the sessions it
  /// starts report to. Set by its machine's server before a call goes to
  /// another machine's.
  public var channelChatID: String?

  public init(machineID: String, sessionID: String? = nil, channelID: String? = nil,
              channelConversation: ChannelConversation? = nil, fromMachine: String? = nil, permission: String? = nil,
              permissionRank: Int? = nil, toolGroups: Set<ToolGroup>? = nil, channelChatID: String? = nil) {
    self.machineID = machineID
    self.sessionID = sessionID
    self.channelID = channelID
    self.channelConversation = channelConversation
    self.fromMachine = fromMachine
    self.permission = permission
    self.permissionRank = permissionRank
    self.toolGroups = toolGroups
    self.channelChatID = channelChatID
  }

  /// The side pane that receives tabs created by this call, independent of
  /// which chat is on screen when the work finishes.
  public var assetOwner: String? {
    sessionID ?? channelID.map {
      BrowserTab.channelOwner($0, thread: channelConversation?.isMain == true ? nil : channelConversation?.id)
    }
  }

  /// A chat session, rather than a channel or an agent outside Woven Matter:
  /// the sessions it starts are its subagents.
  public var isChatSession: Bool { sessionID != nil && channelID == nil }
}

/// A group of Woven tools a session or a channel may be allowed or refused. Tools
/// in no group (goals, places, channels) are always offered.
public enum ToolGroup: String, Codable, Sendable, Hashable, CaseIterable, Identifiable {
  case notes, history, sessions, timers, scheduledTasks, library, vault, browser, computer

  public var id: String { rawValue }

  public var title: String {
    switch self {
    case .notes: "Notes"
    case .history: "Conversation history"
    case .sessions: "Session management"
    case .timers: "Timers"
    case .scheduledTasks: "Scheduled tasks"
    case .library: "Library"
    case .vault: "Vault"
    case .browser: "Browser Use"
    case .computer: "Computer Use"
    }
  }

  /// What a session or a channel may use when neither it nor any setting says otherwise.
  public static let standard: Set<ToolGroup> = Set(allCases).subtracting([.computer])

  /// Tool groups in the in-app core. A computer adds its own services.
  public static let onDevice: Set<ToolGroup> = [.notes, .history, .sessions, .vault]

  /// The groups a device's sessions are not given by default: a device
  /// reaches only its own sessions. A session, or that device's own defaults
  /// for its runtime, may still choose them.
  public static let notOnDevices: Set<ToolGroup> = [.sessions]

  /// The synced setting holding the groups new chats may use, as an array of names.
  public static let defaultsSetting = "tools.defaults"
}

/// Carries out one Woven tool on the machine asked, for a caller on another
/// machine: a tool that concerns this machine (a session it runs) is sent
/// here by the caller's own server. Only servers send it.
public struct CallTool: Request {
  public static let method = "tools.call"
  public typealias Reply = ToolResult
  public var name: String
  public var arguments: JSONValue
  public var caller: ToolCaller

  public init(name: String, arguments: JSONValue, caller: ToolCaller) {
    self.name = name
    self.arguments = arguments
    self.caller = caller
  }
}

/// Asked of another machine's server before a browser call is handed to one:
/// whether the Woven Matter app is open on its Mac to carry the call out, and
/// how long ago the person last used that Mac.
public struct BrowserWindowStatus: Request {
  public static let method = "tools.ui.browserWindow"

  public struct Reply: Codable, Sendable, Hashable {
    /// The app is open there and takes browser calls.
    public var open: Bool
    /// Seconds since that Mac last had keyboard, mouse or trackpad input,
    /// counted on that Mac; nil when it cannot say.
    public var idleSeconds: Double?

    public init(open: Bool, idleSeconds: Double?) {
      self.open = open
      self.idleSeconds = idleSeconds
    }
  }

  public init() {}
}

/// For the UI on the server's own Mac: delivers each browser, computer-use or
/// visual-reply preview call the server wants carried out. The UI answers each with `AnswerUITool`.
public struct SubscribeUITools: Subscription {
  public static let method = "tools.ui.subscribe"
  public typealias Reply = Done
  public typealias Event = UIToolCall
  public init() {}
}

/// One call for the UI to carry out.
public struct UIToolCall: Codable, Sendable, Hashable, Identifiable {
  public var id: String
  /// `browser`, `computer` or `preview_html`.
  public var tool: String
  public var arguments: JSONValue
  /// The calling session, or for a channel browser call, its chat’s strip key.
  public var sessionID: String?
  /// The machine a browser tab the call opens belongs to: its localhost is
  /// that machine's own. Nil for this machine's, and for a channel's.
  public var machineID: String?

  public init(id: String, tool: String, arguments: JSONValue, sessionID: String?, machineID: String? = nil) {
    self.id = id
    self.tool = tool
    self.arguments = arguments
    self.sessionID = sessionID
    self.machineID = machineID
  }
}

/// The UI's answer to a `UIToolCall`.
public struct AnswerUITool: Request {
  public static let method = "tools.ui.answer"
  public typealias Reply = Done
  public var id: String
  public var result: ToolResult

  public init(id: String, result: ToolResult) {
    self.id = id
    self.result = result
  }
}
