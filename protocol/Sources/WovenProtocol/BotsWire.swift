import Foundation

// Swift copies of the `bots/src/protocol.ts` shapes the UI decodes. That file
// is the one definition; these follow it field for field, with its names.
// `bots/test/fixtures/wire.json` holds one example of each, and
// `BotsWireTests` decodes every one of them with these types.

public enum BotsWire {
  // MARK: Bots

  public struct ModelLimitSummary: Codable, Sendable, Hashable {
    public var model: String
    public var account: String
    /// "five_hour", "weekly", "usage" or "credits".
    public var kind: String
    /// Epoch ms, only when the provider returned it.
    public var resetsAt: Double?
    /// Epoch ms: when it is tried again.
    public var retryAt: Double
  }

  public struct ModelStatusSummary: Codable, Sendable, Hashable {
    /// "fallback", "paused" or "returned".
    public var kind: String
    /// Epoch ms of the change.
    public var at: Double
    public var primary: String
    public var active: String
    public var limits: [ModelLimitSummary]
  }

  public struct BotSummary: Codable, Sendable, Hashable, Identifiable {
    public var id: String
    public var name: String
    public var createdAt: String
    public var groupId: String?
    public var profileId: String
    public var profileName: String
    public var defaultProfile: Bool
    public var modelStatus: ModelStatusSummary?
  }

  public struct DeletedBotSummary: Codable, Sendable, Hashable, Identifiable {
    public var id: String
    public var name: String
    public var createdAt: String
    public var groupId: String?
    public var profileId: String
    public var profileName: String
    public var defaultProfile: Bool
    public var modelStatus: ModelStatusSummary?
    public var deletedAt: String
  }

  public struct ThreadSummary: Codable, Sendable, Hashable {
    public var pinned: Bool?
    public var conversationId: Int
    public var parentConversationId: Int
    public var forkedAt: Int
    public var title: String?
    public var createdAt: String
  }

  public struct Group: Codable, Sendable, Hashable, Identifiable {
    public var id: String
    public var name: String
    public var position: Int
  }

  /// `groups.create`.
  public struct GroupResult: Codable, Sendable, Hashable {
    public var group: Group
  }

  /// `groups.list`.
  public struct GroupsList: Codable, Sendable, Hashable {
    public var groups: [Group]
  }

  /// `bots.list`.
  public struct BotsList: Codable, Sendable, Hashable {
    public var bots: [BotSummary]
  }

  /// `bots.listDeleted`.
  public struct DeletedBotsList: Codable, Sendable, Hashable {
    public var bots: [DeletedBotSummary]
  }

  /// `bots.create`, `bots.rename` and the other changes of one bot.
  public struct BotResult: Codable, Sendable, Hashable {
    public var bot: BotSummary
  }

  /// `threads.list`.
  public struct ThreadsList: Codable, Sendable, Hashable {
    public var threads: [ThreadSummary]
  }

  /// `thread.fork`, `thread.setPinned`.
  public struct ThreadResult: Codable, Sendable, Hashable {
    public var thread: ThreadSummary
  }

  /// `bots.purge`.
  public struct PurgeResult: Codable, Sendable, Hashable {
    /// Whether the bot's folder was removed.
    public struct Environment: Codable, Sendable, Hashable {
      public var removed: Bool
      public var error: String?
    }
    public var purged: Bool
    public var tables: Int
    public var environment: Environment?
  }

  /// `user.get`, `user.setName`.
  public struct UserName: Codable, Sendable, Hashable {
    public var name: String
  }

  /// `memory.list` and each memory change: the bot's facts after it.
  public struct MemoryList: Codable, Sendable, Hashable {
    public var facts: [String]
  }

  /// One bot's chats with a turn running: its main chat and its own threads by
  /// conversation id, ascending.
  public struct Run: Codable, Sendable, Hashable {
    public var botId: String
    public var main: Bool
    public var threads: [Int]
  }

  /// `runs.list`: only the bots with something running.
  public struct RunsList: Codable, Sendable, Hashable {
    public var runs: [Run]
  }

  // MARK: Profiles and models

  public struct PoolModelSummary: Codable, Sendable, Hashable {
    public var model: String
    public var useFor: String
  }

  public struct ProfileSummary: Codable, Sendable, Hashable, Identifiable {
    public var id: String
    public var name: String
    public var main: String
    public var reasoning: String
    public var fallbacks: [String]?
    public var memoryModel: String?
    public var memoryReasoning: String
    public var guidance: String?
    public var pool: [PoolModelSummary]
    public var `default`: Bool?
  }

  public struct ProfilesList: Codable, Sendable, Hashable {
    public var defaultId: String
    public var profiles: [ProfileSummary]
  }

  public struct OnboardingStatus: Codable, Sendable, Hashable {
    public var profileId: String
    public var mainModel: String
    public var mainModelAvailable: Bool
    public var signedIn: Bool
    public var needed: Bool
  }

  /// USD per million tokens.
  public struct PriceRates: Codable, Sendable, Hashable {
    public var input: Double
    public var output: Double
    public var cacheRead: Double
    public var cacheWrite: Double
  }

  public struct PriceTier: Codable, Sendable, Hashable {
    public var input: Double
    public var output: Double
    public var cacheRead: Double
    public var cacheWrite: Double
    public var inputTokensAbove: Double
  }

  public struct ModelPricing: Codable, Sendable, Hashable {
    /// "listed", "zero" or "unknown".
    public var status: String
    public var rates: PriceRates?
    public var tiers: [PriceTier]?
    public var source: String?
  }

  public struct ModelAccess: Codable, Sendable, Hashable {
    /// "subscription", "api_key" or "unknown".
    public var kind: String
    public var label: String
  }

  public struct ModelOption: Codable, Sendable, Hashable, Identifiable {
    public struct Limit: Codable, Sendable, Hashable {
      public var kind: String
      public var label: String
      public var account: String
      public var resetsAt: Double?
    }
    public var id: String
    public var name: String
    public var reasoning: Bool
    public var contextWindow: Double
    /// The windows it can run with, when there is a choice.
    public var contextWindows: [Double]?
    public var maxTokens: Double?
    public var input: [String]?
    public var unsupportedReasoning: [String]?
    public var pricing: ModelPricing
    public var limit: Limit?
  }

  public struct ProviderModels: Codable, Sendable, Hashable, Identifiable {
    public var id: String
    public var name: String
    public var access: ModelAccess
    public var models: [ModelOption]
  }

  public struct Roles: Codable, Sendable, Hashable {
    public var titles: String
    public var titlesReasoning: String
  }

  /// `models.catalog`.
  public struct ModelCatalog: Codable, Sendable, Hashable {
    public var providers: [ProviderModels]
    public var roles: Roles
    public var reasoningLevels: [String]
  }

  /// `models.setRoles`.
  public struct RolesResult: Codable, Sendable, Hashable {
    public var roles: Roles
    public var restartRequired: Bool
  }

  // MARK: Conversations

  public struct DisplayEntry: Codable, Sendable, Hashable, Identifiable {
    public var id: Int
    /// The conversation that owns the entry; differs from the viewed one for inherited entries.
    public var conversationId: Int
    /// "user" or "assistant".
    public var role: String
    public var text: String
    /// The saved message timestamp, in epoch milliseconds.
    public var createdAt: Int64
    public var error: String?
    /// "signIn" or "limit".
    public var issue: String?
    public var stopped: Bool?
    /// Visual replies the bot published here with `render_html`.
    public var visualReplies: [VisualReply]?
    /// Images the person attached to their message, or the files the bot handed back
    /// with `send_file`, in the host's content store.
    public var attachments: [Attachment]?
  }

  public struct ConversationSnapshot: Codable, Sendable, Hashable {
    public var subscriptionId: JSONValue?
    public var botId: String
    public var conversationId: Int
    public var mainConversationId: Int
    public var threadOrigin: DisplayEntry?
    public var entries: [DisplayEntry]
    public var running: Bool
    public var streaming: String?
  }

  public enum StreamEvent: Codable, Sendable, Hashable {
    case run(started: Bool)
    case assistantStart(text: String)
    case delta(text: String)
    case entry(DisplayEntry)
    case error(message: String)

    private enum Key: String, CodingKey { case kind, state, text, entry, message }

    public init(from decoder: any Decoder) throws {
      let container = try decoder.container(keyedBy: Key.self)
      switch try container.decode(String.self, forKey: .kind) {
      case "run":
        let state = try container.decode(String.self, forKey: .state)
        guard state == "start" || state == "end" else {
          throw DecodingError.dataCorruptedError(forKey: .state, in: container, debugDescription: "Unknown run state \(state)")
        }
        self = .run(started: state == "start")
      case "assistant_start": self = .assistantStart(text: try container.decode(String.self, forKey: .text))
      case "delta": self = .delta(text: try container.decode(String.self, forKey: .text))
      case "entry": self = .entry(try container.decode(DisplayEntry.self, forKey: .entry))
      case "error": self = .error(message: try container.decode(String.self, forKey: .message))
      case let other:
        throw DecodingError.dataCorruptedError(forKey: .kind, in: container, debugDescription: "Unknown stream event \(other)")
      }
    }

    public func encode(to encoder: any Encoder) throws {
      var container = encoder.container(keyedBy: Key.self)
      switch self {
      case .run(let started):
        try container.encode("run", forKey: .kind)
        try container.encode(started ? "start" : "end", forKey: .state)
      case .assistantStart(let text):
        try container.encode("assistant_start", forKey: .kind)
        try container.encode(text, forKey: .text)
      case .delta(let text):
        try container.encode("delta", forKey: .kind)
        try container.encode(text, forKey: .text)
      case .entry(let entry):
        try container.encode("entry", forKey: .kind)
        try container.encode(entry, forKey: .entry)
      case .error(let message):
        try container.encode("error", forKey: .kind)
        try container.encode(message, forKey: .message)
      }
    }
  }

  // MARK: Pushes

  /// A message the runtime pushes, as `SubscribeBots` delivers it.
  public enum Message: Codable, Sendable, Hashable {
    case event(botId: String, conversationId: Int, event: StreamEvent)
    case botsChanged
    case groupsChanged
    case threadsChanged(botId: String)
    case memoryChanged(botId: String)
    case userChanged
    /// The bot's chats with a turn running changed; empty when none is.
    case runsChanged(botId: String, main: Bool, threads: [Int])

    private enum Key: String, CodingKey { case type, botId, conversationId, event, main, threads }

    public init(from decoder: any Decoder) throws {
      let container = try decoder.container(keyedBy: Key.self)
      switch try container.decode(String.self, forKey: .type) {
      case "event":
        self = .event(botId: try container.decode(String.self, forKey: .botId),
                      conversationId: try container.decode(Int.self, forKey: .conversationId),
                      event: try container.decode(StreamEvent.self, forKey: .event))
      case "bots.changed": self = .botsChanged
      case "groups.changed": self = .groupsChanged
      case "threads.changed": self = .threadsChanged(botId: try container.decode(String.self, forKey: .botId))
      case "memory.changed": self = .memoryChanged(botId: try container.decode(String.self, forKey: .botId))
      case "user.changed": self = .userChanged
      case "runs.changed":
        self = .runsChanged(botId: try container.decode(String.self, forKey: .botId),
                            main: try container.decode(Bool.self, forKey: .main),
                            threads: try container.decode([Int].self, forKey: .threads))
      case let other:
        throw DecodingError.dataCorruptedError(forKey: .type, in: container, debugDescription: "Unknown channels message \(other)")
      }
    }

    public func encode(to encoder: any Encoder) throws {
      var container = encoder.container(keyedBy: Key.self)
      switch self {
      case .event(let botId, let conversationId, let event):
        try container.encode("event", forKey: .type)
        try container.encode(botId, forKey: .botId)
        try container.encode(conversationId, forKey: .conversationId)
        try container.encode(event, forKey: .event)
      case .botsChanged: try container.encode("bots.changed", forKey: .type)
      case .groupsChanged: try container.encode("groups.changed", forKey: .type)
      case .threadsChanged(let botId):
        try container.encode("threads.changed", forKey: .type)
        try container.encode(botId, forKey: .botId)
      case .memoryChanged(let botId):
        try container.encode("memory.changed", forKey: .type)
        try container.encode(botId, forKey: .botId)
      case .userChanged: try container.encode("user.changed", forKey: .type)
      case .runsChanged(let botId, let main, let threads):
        try container.encode("runs.changed", forKey: .type)
        try container.encode(botId, forKey: .botId)
        try container.encode(main, forKey: .main)
        try container.encode(threads, forKey: .threads)
      }
    }
  }
}
