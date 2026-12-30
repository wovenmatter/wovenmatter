import Foundation

// Moving one channel from its machine to another Woven machine. The
// channel's machine's server runs it with the target machine's server over
// their server-to-server connection: it stops the channel, writes it out (its
// rows and its folder), sends it, and asks the target to start it. Only once
// the target holds the channel and every chat of it does the target become
// its machine (the channel's library row); the old machine then removes its
// copy. Until that switch, a failure leaves the channel where it was, started
// again. The channel's other machine-wide parts (settings, profiles, the
// sidebar) are the library's and do not move.

/// Moves channel `channelID` to `targetMachineID`. Sent to the channel's
/// machine's server; replies once the channel runs there, or fails with what
/// went wrong (the channel then runs where it was again). Progress is in
/// `ChannelsStatus.moving`.
public struct MoveChannel: Request {
  public static let method = "channels.move"
  public typealias Reply = Done
  public var channelID: String
  public var targetMachineID: String
  public init(channelID: String, targetMachineID: String) {
    self.channelID = channelID
    self.targetMachineID = targetMachineID
  }
}

public enum ChannelsTransferPhase: String, Codable, Sendable, Hashable {
  /// Stopping the channel on its machine.
  case stopping
  /// Writing the channel out.
  case exporting
  /// Sending it.
  case copying
  /// The target reads it in, starts it, and checks it has every chat.
  case starting
  /// The old machine removes its copy.
  case removing
}

public struct ChannelsTransferProgress: Codable, Sendable, Hashable {
  public var channelID: String
  public var targetMachineID: String
  public var phase: ChannelsTransferPhase
  /// Bytes sent and to send, while copying.
  public var bytesSent: Int64?
  public var bytesTotal: Int64?
  /// What the move waits for, when it waits.
  public var message: String?

  public init(channelID: String, targetMachineID: String, phase: ChannelsTransferPhase, bytesSent: Int64? = nil,
              bytesTotal: Int64? = nil, message: String? = nil) {
    self.channelID = channelID
    self.targetMachineID = targetMachineID
    self.phase = phase
    self.bytesSent = bytesSent
    self.bytesTotal = bytesTotal
    self.message = message
  }
}

// MARK: Between the two servers

/// One file of a move, by its name (`channel.sqlite`, the channel's rows;
/// `files.tar`, its folder).
public struct ChannelsTransferFile: Codable, Sendable, Hashable {
  public var path: String
  public var size: Int64
  /// SHA-256, lowercase hex.
  public var digest: String

  public init(path: String, size: Int64, digest: String) {
    self.path = path
    self.size = size
    self.digest = digest
  }
}

/// What the target must hold before it becomes the channel's machine, as the
/// old machine's library had it when the channel stopped.
public struct ChannelsTransferExpected: Codable, Sendable, Hashable {
  public struct Chat: Codable, Sendable, Hashable {
    public var channelID: String
    public var conversationID: Int
    /// The old machine's session for it, whose state the new machine's session takes on.
    public var session: CarriedSession

    public init(channelID: String, conversationID: Int, session: CarriedSession) {
      self.channelID = channelID
      self.conversationID = conversationID
      self.session = session
    }
  }

  /// What the person set on a channel chat's session: carried to the session
  /// the new machine saves the chat under.
  public struct CarriedSession: Codable, Sendable, Hashable {
    public var title: String
    public var archived: Bool
    public var archivedAt: Int64
    public var folderID: String?
    public var pinned: Bool
    /// The newest item seen, by its `createdAt` in milliseconds.
    public var readAt: Int64
    /// The newest item when it was settled, in milliseconds; 0 when it is not.
    public var settledAt: Int64
    public var settledOrder: String
    /// Its place among those pinned in the Inbox; 0 when it is not.
    public var inboxPinOrder: Int64
    public var createdAt: Int64

    public init(title: String, archived: Bool, archivedAt: Int64, folderID: String?, pinned: Bool, readAt: Int64,
                settledAt: Int64 = 0, settledOrder: String = "", inboxPinOrder: Int64 = 0, createdAt: Int64) {
      self.title = title
      self.archived = archived
      self.archivedAt = archivedAt
      self.folderID = folderID
      self.pinned = pinned
      self.readAt = readAt
      self.settledAt = settledAt
      self.settledOrder = settledOrder
      self.inboxPinOrder = inboxPinOrder
      self.createdAt = createdAt
    }
  }

  public var channels: [String]
  public var chats: [Chat]
  /// How far the old machine's library held the channel's entries (`channel:<id>`).
  public var checkpoints: [String: Int64]

  public init(channels: [String], chats: [Chat], checkpoints: [String: Int64]) {
    self.channels = channels
    self.chats = chats
    self.checkpoints = checkpoints
  }
}

/// The channel's machine opens a move on the target's server: the files that follow and what to expect.
public struct ReceiveChannels: Request {
  public static let method = "channels.move.receive"
  public typealias Reply = Done
  public var transferID: String
  public var channelID: String
  public var files: [ChannelsTransferFile]
  public var expected: ChannelsTransferExpected
  /// Where the old machine had counted the channel's part of its store to:
  /// the target counts what comes after it.
  public var usagePlace: String?
  public init(transferID: String, channelID: String, files: [ChannelsTransferFile], expected: ChannelsTransferExpected,
              usagePlace: String? = nil) {
    self.transferID = transferID
    self.channelID = channelID
    self.files = files
    self.expected = expected
    self.usagePlace = usagePlace
  }
}

/// The next piece of one file, written at `offset`.
public struct ReceiveChannelsPiece: Request {
  public static let method = "channels.move.piece"
  public typealias Reply = Done
  public var transferID: String
  public var path: String
  public var offset: Int64
  public var data: Data
  public init(transferID: String, path: String, offset: Int64, data: Data) {
    self.transferID = transferID
    self.path = path
    self.offset = offset
    self.data = data
  }
}

/// Every file is sent: the target checks them, reads the channel in, starts
/// it and replies once it holds every expected chat. Until the commit, the
/// target removes the channel again if the old machine goes away.
public struct StartReceivedChannels: Request {
  public static let method = "channels.move.start"
  public typealias Reply = Done
  public var transferID: String
  public init(transferID: String) { self.transferID = transferID }
}

/// What the machine a channel leaves knows of its timers and wake-ups at the switch. They are the
/// channel's, so nothing of them changes: this is what sync may not have brought the target yet.
public struct ChannelsCarriedTimers: Codable, Sendable, Hashable {
  /// The latest deletions of scheduler entries, then the channel's own, as they sync.
  public var rows: [SyncRow]
  /// When each of the channel's last fired, in milliseconds, which only that machine knows.
  public var firedAt: [String: Int64]

  public init(rows: [SyncRow], firedAt: [String: Int64]) {
    self.rows = rows
    self.firedAt = firedAt
  }
}

/// The switch: the target makes itself the channel's machine.
public struct CommitReceivedChannels: Request {
  public static let method = "channels.move.commit"
  public typealias Reply = Done
  public var transferID: String
  public var timers: ChannelsCarriedTimers?
  public init(transferID: String, timers: ChannelsCarriedTimers? = nil) {
    self.transferID = transferID
    self.timers = timers
  }
}

/// The old machine gives up: the target removes what it received.
public struct AbortReceivedChannels: Request {
  public static let method = "channels.move.abort"
  public typealias Reply = Done
  public var transferID: String
  public init(transferID: String) { self.transferID = transferID }
}

/// Whether the target made itself the channel's machine, for an old machine
/// that lost the commit's reply. While the channel starts on the target
/// before the switch, the old machine also sends it every few seconds: a
/// target that hears nothing of its move for a minute gives it back.
public struct ReceivedChannelsState: Request {
  public static let method = "channels.move.state"
  public typealias Reply = ReceivedChannelsOutcome
  public var transferID: String
  public init(transferID: String) { self.transferID = transferID }
}

public enum ReceivedChannelsOutcome: String, Codable, Sendable, Hashable {
  /// The target is the channel's machine.
  case committed
  /// The target still holds the move, not yet committed, or is still giving it back.
  case pending
  /// The target holds nothing of it (aborted, or never received).
  case none
}
