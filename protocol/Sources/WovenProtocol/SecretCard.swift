import Foundation

/// Only display metadata travels with a prompt. Older clients see an approval
/// with no options and cannot accidentally post a password as a normal answer.
public struct SecretCard: Codable, Sendable, Hashable {
  public struct Field: Codable, Sendable, Hashable {
    public let name: String
    public let label: String
    public let optional: Bool
    public init(name: String, label: String, optional: Bool = false) {
      self.name = name
      self.label = label
      self.optional = optional
    }
  }

  public let label: String
  public let localOnly: Bool
  public let machine: String
  public let reason: String
  public let url: URL?
  public let fields: [Field]
  public let disclosure: String

  public init(label: String, localOnly: Bool, machine: String, reason: String, url: URL?, fields: [Field], disclosure: String) {
    self.label = label
    self.localOnly = localOnly
    self.machine = machine
    self.reason = reason
    self.url = url
    self.fields = fields
    self.disclosure = disclosure
  }
}

/// The person's answer to a channel's private card, direct from the app to the
/// server of the channel's machine. Never a `ChannelsCall`, which reaches the
/// channels runtime. No `values`: declined.
public struct AnswerChannelSecret: Request {
  public static let method = "channels.answerSecret"
  public typealias Reply = Done
  public let channelID: String
  public let conversationID: Int
  public let promptID: String
  public let values: [String: String]?
  public init(channelID: String, conversationID: Int, promptID: String, values: [String: String]?) {
    self.channelID = channelID
    self.conversationID = conversationID
    self.promptID = promptID
    self.values = values
  }
}

/// Direct to the owner. Never a PromptAnswer, transcript item or tool argument.
public struct SubmitSecret: Request {
  public static let method = "session.submitSecret"
  public typealias Reply = Done
  public let sessionID: String
  public let promptID: String
  public let values: [String: String]
  public init(sessionID: String, promptID: String, values: [String: String]) {
    self.sessionID = sessionID
    self.promptID = promptID
    self.values = values
  }
}
