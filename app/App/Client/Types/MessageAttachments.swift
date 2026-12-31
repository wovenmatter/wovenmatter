import Foundation
import WovenProtocol

public enum AgentMessageAttachmentKind: String, Hashable, Sendable {
  case image
  case file
  case note
  case conversation
}

/// A file queued in the composer, staged on this Mac until the message is sent.
public struct AgentFileAttachmentDraft: Equatable, Identifiable, Sendable {
  public let id: String
  public let kind: AgentMessageAttachmentKind
  public let fileName: String
  public let mimeType: String
  public let sizeBytes: Int64
  public let contentHash: String
  public let localURL: URL

  public init(
    id: String = UUID().uuidString.lowercased(),
    kind: AgentMessageAttachmentKind,
    fileName: String,
    mimeType: String,
    sizeBytes: Int64,
    contentHash: String,
    localURL: URL
  ) {
    precondition(kind == .image || kind == .file)
    self.id = id
    self.kind = kind
    self.fileName = fileName
    self.mimeType = mimeType
    self.sizeBytes = sizeBytes
    self.contentHash = contentHash
    self.localURL = localURL
  }

  /// The file as a message carries it, by its content.
  public var attachment: Attachment {
    Attachment(name: fileName, mimeType: mimeType, digest: contentHash, size: sizeBytes)
  }
}

/// A note or chat queued in the composer. The server reads it when the message is sent.
public struct AgentMessageReferenceDraft: Equatable, Identifiable, Sendable {
  public let id: String
  public let kind: AgentMessageAttachmentKind
  public let resourceID: String
  public let titleSnapshot: String

  public init(id: String = UUID().uuidString.lowercased(), kind: AgentMessageAttachmentKind,
              resourceID: String, titleSnapshot: String) {
    precondition(kind == .note || kind == .conversation)
    self.id = id
    self.kind = kind
    self.resourceID = resourceID
    self.titleSnapshot = titleSnapshot
  }
}

public enum AgentMessageAttachmentDraft: Equatable, Identifiable, Sendable {
  case file(AgentFileAttachmentDraft)
  case reference(AgentMessageReferenceDraft)

  public var id: String {
    switch self {
    case .file(let value): value.id
    case .reference(let value): value.id
    }
  }

  public var kind: AgentMessageAttachmentKind {
    switch self {
    case .file(let value): value.kind
    case .reference(let value): value.kind
    }
  }

  public var displayName: String {
    switch self {
    case .file(let value): value.fileName
    case .reference(let value): value.titleSnapshot
    }
  }
}

/// What the person sends: the text, the queued attachments and the artifacts and browser tabs open beside the chat.
public struct AgentMessageInput: Equatable, Sendable {
  public let text: String
  public let attachments: [AgentMessageAttachmentDraft]
  public let visibleWorkspace: WorkspaceVisibleContext?

  public init(text: String, attachments: [AgentMessageAttachmentDraft] = [], visibleWorkspace: WorkspaceVisibleContext? = nil) {
    self.text = text
    self.attachments = attachments
    self.visibleWorkspace = visibleWorkspace
  }

  /// A goal changes the session without adding a message to the transcript.
  var goal: String? {
    let command = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard attachments.isEmpty, command.lowercased().hasPrefix("/goal ") else { return nil }
    return String(command.dropFirst(6))
  }

  public var hasContent: Bool {
    !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !attachments.isEmpty
  }
}

public enum AgentMessageAttachmentError: LocalizedError, Equatable, Sendable {
  case tooManyFiles(maximum: Int)
  case fileTooLarge(name: String, maximumBytes: Int64)
  case totalTooLarge(maximumBytes: Int64)
  case unreadableFile(String)
  case unsupportedForAgent(String)

  public var errorDescription: String? {
    switch self {
    case .tooManyFiles(let maximum):
      "Attach up to \(maximum) files to one message."
    case .fileTooLarge(let name, let maximumBytes):
      "\(name) is larger than the \(ByteCountFormatter.string(fromByteCount: maximumBytes, countStyle: .file)) attachment limit."
    case .totalTooLarge(let maximumBytes):
      "The attachments exceed the \(ByteCountFormatter.string(fromByteCount: maximumBytes, countStyle: .file)) message limit."
    case .unreadableFile(let name):
      "Woven Matter could not read \(name)."
    case .unsupportedForAgent(let detail):
      detail
    }
  }
}

public enum AgentMessageAttachmentLimits {
  public static let maximumCount = 8
  public static let maximumFileBytes: Int64 = 25 * 1_024 * 1_024
  public static let maximumTotalBytes: Int64 = 50 * 1_024 * 1_024
  public static let maximumReferenceCharacters = 200_000

  /// Refuses a file, or a chat attached as one, too large to be sent.
  public static func check(_ name: String, size: Int64, maximumBytes: Int64) throws {
    guard size <= maximumBytes else { throw AgentMessageAttachmentError.fileTooLarge(name: name, maximumBytes: maximumBytes) }
  }

  /// Throws what is wrong when files of these sizes are more than one message takes.
  static func check(sizes: [Int64]) throws {
    guard sizes.count <= maximumCount else { throw AgentMessageAttachmentError.tooManyFiles(maximum: maximumCount) }
    guard sizes.reduce(0, +) <= maximumTotalBytes else {
      throw AgentMessageAttachmentError.totalTooLarge(maximumBytes: maximumTotalBytes)
    }
  }
}

extension [AgentMessageAttachmentDraft] {
  /// The files among them, without notes and chats.
  var files: [AgentFileAttachmentDraft] {
    compactMap { if case .file(let file) = $0 { file } else { nil } }
  }

  /// Queues an attachment in a composer, each file, note or chat once, within what one message takes.
  mutating func attach(_ attachment: AgentMessageAttachmentDraft) throws {
    let duplicate = contains { existing in
      switch (existing, attachment) {
      case (.file(let lhs), .file(let rhs)): lhs.contentHash == rhs.contentHash
      case (.reference(let lhs), .reference(let rhs)): lhs.kind == rhs.kind && lhs.resourceID == rhs.resourceID
      default: false
      }
    }
    guard !duplicate else { return }
    try AgentMessageAttachmentLimits.check(sizes: (self + [attachment]).files.map(\.sizeBytes))
    append(attachment)
  }

  /// These with each note and chat as the file `export` makes of it, which has its size only then.
  /// Throws when one of them, or all together, are more than a message takes: a caller sends
  /// nothing before that is known.
  @MainActor
  func exported(
    by export: (AgentMessageReferenceDraft) async throws -> (data: Data, attachment: Attachment)
  ) async throws -> [(draft: AgentMessageAttachmentDraft, export: (data: Data, attachment: Attachment)?)] {
    var sizes = files.map(\.sizeBytes)
    for file in files {
      try AgentMessageAttachmentLimits.check(file.fileName, size: file.sizeBytes, maximumBytes: AgentMessageAttachmentLimits.maximumFileBytes)
    }
    try AgentMessageAttachmentLimits.check(sizes: sizes)
    var exported: [(draft: AgentMessageAttachmentDraft, export: (data: Data, attachment: Attachment)?)] = []
    for draft in self {
      guard case .reference(let reference) = draft else {
        exported.append((draft, nil))
        continue
      }
      try Task.checkCancellation()
      let file = try await export(reference)
      try AgentMessageAttachmentLimits.check(file.attachment.name, size: file.attachment.size,
                                             maximumBytes: AgentMessageAttachmentLimits.maximumFileBytes)
      sizes.append(file.attachment.size)
      try AgentMessageAttachmentLimits.check(sizes: sizes)
      exported.append((draft, file))
    }
    return exported
  }
}
