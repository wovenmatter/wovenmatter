import Foundation

// Swift copies of the `channels/src/protocol.ts` shapes the UI decodes. That file
// is the one definition; these follow it field for field, with its names.
// `channels/test/fixtures/wire.json` holds one example of each, and
// `ChannelsWireTests` decodes every one of them with these types.

public enum ChannelsWire {
  // MARK: Channels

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

  public struct ChannelSummary: Codable, Sendable, Hashable, Identifiable {
    public var id: String
    public var name: String
    public var createdAt: String
    public var profileId: String
    public var profileName: String
    public var defaultProfile: Bool
    public var modelStatus: ModelStatusSummary?
    /// Stopped here while it moves to another machine.
    public var moving: Bool?
  }

  public struct DeletedChannelSummary: Codable, Sendable, Hashable, Identifiable {
    public var id: String
    public var name: String
    public var createdAt: String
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

  /// `channels.list`.
  public struct ChannelsList: Codable, Sendable, Hashable {
    public var channels: [ChannelSummary]
  }

  /// `channels.listDeleted`.
  public struct DeletedChannelsList: Codable, Sendable, Hashable {
    public var channels: [DeletedChannelSummary]
  }

  /// `channels.create`, `channels.rename` and the other changes of one channel.
  public struct ChannelResult: Codable, Sendable, Hashable {
    public var channel: ChannelSummary
  }

  /// `threads.list`.
  public struct ThreadsList: Codable, Sendable, Hashable {
    public var threads: [ThreadSummary]
  }

  /// `thread.fork`, `thread.setPinned`.
  public struct ThreadResult: Codable, Sendable, Hashable {
    public var thread: ThreadSummary
  }

  /// `channels.purge`.
  public struct PurgeResult: Codable, Sendable, Hashable {
    /// Whether the channel's folder was removed.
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

  /// `memory.list` and each memory change: the channel's facts after it.
  public struct MemoryList: Codable, Sendable, Hashable {
    public var facts: [String]
  }

  /// One channel's chats with a turn running: its main chat and its own threads by
  /// conversation id, ascending.
  public struct Run: Codable, Sendable, Hashable {
    public var channelId: String
    public var main: Bool
    public var threads: [Int]
  }

  /// `runs.list`: only the channels with something running.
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
    /// Nil for the standard speed.
    public var speed: String?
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
    /// The speeds it offers, standard first, when there is a choice.
    public var speeds: [String]?
    public var pricing: ModelPricing
    public var limit: Limit?
  }

  public struct ProviderModels: Codable, Sendable, Hashable, Identifiable {
    public var id: String
    public var name: String
    public var access: ModelAccess
    public var models: [ModelOption]
  }

  /// `models.catalog`.
  public struct ModelCatalog: Codable, Sendable, Hashable {
    public var providers: [ProviderModels]
    public var reasoningLevels: [String]
  }

  // MARK: Conversations

  /// Who sent a message, when not the person: an agent session by its id,
  /// another channel by its id and the conversation it wrote from, a timer or
  /// wake-up of the channel's own by its `source`, or, with none of these, an
  /// agent outside Woven Matter.
  public struct MessageSender: Codable, Sendable, Hashable {
    /// The session's or channel's name when it sent it.
    public var name: String
    public var sessionId: String?
    public var channelId: String?
    public var conversationId: Int?
    /// An `ItemSource`: "subagent" for a session's report to the channel that started it, "timer", "wakeUp",
    /// or "goal" for the conversation's goal, going on.
    public var source: String?
    /// A `SubagentMark.Outcome`, with a report: what it says.
    public var outcome: String?
  }

  public struct DisplayEntry: Codable, Sendable, Hashable, Identifiable {
    public var id: Int
    /// The conversation that owns the entry; differs from the viewed one for inherited entries.
    public var conversationId: Int
    /// "user" or "assistant".
    public var role: String
    /// As the channel reads it: a channel's message starts with a line that says so.
    public var text: String
    /// Who sent a user message, when not the person.
    public var from: MessageSender?
    /// The saved message timestamp, in epoch milliseconds.
    public var createdAt: Int64
    /// Text in a tool round rather than a final answer.
    public var commentary: Bool?
    /// An input that joined the running turn.
    public var steering: Bool?
    public var error: String?
    /// "signIn" or "limit".
    public var issue: String?
    public var stopped: Bool?
    /// Woven's own line about the chat (its goal was met, or paused), not a reply.
    public var notice: Bool?
    /// Visual replies the channel published here with `render_html`.
    public var visualReplies: [VisualReply]?
    /// Sessions the channel started here with `start_session`, as a chat's own notices of them.
    public var sessions: [Notice]?
    /// Files the person attached to their message, or the files the channel handed back
    /// with `send_file`, in the host's content store.
    public var attachments: [Attachment]?
    /// The name the app that sent a user message gave it (`clientId` of `message.send`).
    public var clientId: String?
  }

  public struct ConversationHistory: Codable, Sendable, Hashable {
    public var entries: [DisplayEntry]
    public var beforeEntryId: Int?
  }

  public struct ConversationSnapshot: Codable, Sendable, Hashable {
    public var subscriptionId: JSONValue?
    public var channelId: String
    public var conversationId: Int
    public var mainConversationId: Int
    public var threadOrigin: DisplayEntry?
    public var beforeEntryId: Int?
    public var entries: [DisplayEntry]
    public var running: Bool
    public var streaming: String?
    /// The goal the conversation works toward, until it is met or cleared.
    public var goal: String?
    /// The running reply's checklist, when it has made one.
    public var plan: [PlanEntry]?
    /// The messages queued behind the running reply, by the name their app gave them (`clientId`).
    public var waiting: [String]?
    /// How new that list is, against the `revision` in the answer to a `message.send`.
    public var revision: Int?
  }

  public enum StreamEvent: Codable, Sendable, Hashable {
    case run(started: Bool)
    case assistantStart(text: String)
    case delta(text: String)
    case entry(DisplayEntry)
    /// The running reply's checklist, whole each time; empty when it has none.
    case plan([PlanEntry])
    /// The conversation's goal, set, met or cleared; nil when it has none.
    case goal(String?)
    /// The queued messages, whole each time. One that was taken by this `revision`, and is neither named here nor
    /// came as an entry before this event, will not come.
    case waiting([String], revision: Int)
    case error(message: String)

    private enum Key: String, CodingKey { case kind, state, text, entry, plan, goal, waiting, revision, message }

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
      case "plan": self = .plan(try container.decode([PlanEntry].self, forKey: .plan))
      case "goal": self = .goal(try container.decodeIfPresent(String.self, forKey: .goal))
      case "waiting": self = .waiting(try container.decode([String].self, forKey: .waiting), revision: try container.decode(Int.self, forKey: .revision))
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
      case .plan(let plan):
        try container.encode("plan", forKey: .kind)
        try container.encode(plan, forKey: .plan)
      case .goal(let goal):
        try container.encode("goal", forKey: .kind)
        try container.encodeIfPresent(goal, forKey: .goal)
      case .waiting(let waiting, let revision):
        try container.encode("waiting", forKey: .kind)
        try container.encode(waiting, forKey: .waiting)
        try container.encode(revision, forKey: .revision)
      case .error(let message):
        try container.encode("error", forKey: .kind)
        try container.encode(message, forKey: .message)
      }
    }
  }

  // MARK: Pushes

  /// A message the runtime pushes, as `SubscribeChannels` delivers it.
  public enum Message: Codable, Sendable, Hashable {
    case event(channelId: String, conversationId: Int, event: StreamEvent)
    case channelsChanged
    case threadsChanged(channelId: String)
    case memoryChanged(channelId: String)
    case userChanged
    /// The channel's chats with a turn running changed; empty when none is.
    case runsChanged(channelId: String, main: Bool, threads: [Int])

    private enum Key: String, CodingKey { case type, channelId, conversationId, event, main, threads }

    public init(from decoder: any Decoder) throws {
      let container = try decoder.container(keyedBy: Key.self)
      switch try container.decode(String.self, forKey: .type) {
      case "event":
        self = .event(channelId: try container.decode(String.self, forKey: .channelId),
                      conversationId: try container.decode(Int.self, forKey: .conversationId),
                      event: try container.decode(StreamEvent.self, forKey: .event))
      case "channels.changed": self = .channelsChanged
      case "threads.changed": self = .threadsChanged(channelId: try container.decode(String.self, forKey: .channelId))
      case "memory.changed": self = .memoryChanged(channelId: try container.decode(String.self, forKey: .channelId))
      case "user.changed": self = .userChanged
      case "runs.changed":
        self = .runsChanged(channelId: try container.decode(String.self, forKey: .channelId),
                            main: try container.decode(Bool.self, forKey: .main),
                            threads: try container.decode([Int].self, forKey: .threads))
      case let other:
        throw DecodingError.dataCorruptedError(forKey: .type, in: container, debugDescription: "Unknown channels message \(other)")
      }
    }

    public func encode(to encoder: any Encoder) throws {
      var container = encoder.container(keyedBy: Key.self)
      switch self {
      case .event(let channelId, let conversationId, let event):
        try container.encode("event", forKey: .type)
        try container.encode(channelId, forKey: .channelId)
        try container.encode(conversationId, forKey: .conversationId)
        try container.encode(event, forKey: .event)
      case .channelsChanged: try container.encode("channels.changed", forKey: .type)
      case .threadsChanged(let channelId):
        try container.encode("threads.changed", forKey: .type)
        try container.encode(channelId, forKey: .channelId)
      case .memoryChanged(let channelId):
        try container.encode("memory.changed", forKey: .type)
        try container.encode(channelId, forKey: .channelId)
      case .userChanged: try container.encode("user.changed", forKey: .type)
      case .runsChanged(let channelId, let main, let threads):
        try container.encode("runs.changed", forKey: .type)
        try container.encode(channelId, forKey: .channelId)
        try container.encode(main, forKey: .main)
        try container.encode(threads, forKey: .threads)
      }
    }
  }
}
