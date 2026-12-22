import Foundation

/// A saved web address or a file in the content store. A file has an empty
/// address and never carries a path from the machine that saved it.
public struct VaultItem: Codable, Sendable, Hashable, Identifiable {
  public let id: String
  public let url: String
  public let attachment: Attachment?
  public let title: String
  public let note: String
  public let savedAt: Date

  public init(id: String, url: String, attachment: Attachment? = nil, title: String, note: String, savedAt: Date) {
    self.id = id
    self.url = url
    self.attachment = attachment
    self.title = title
    self.note = note
    self.savedAt = savedAt
  }

  public static func webURL(_ text: String) -> URL? {
    guard text.utf8.count <= 8192, !text.contains(where: { $0.isWhitespace }),
          !text.contains("\\"), !text.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
          let url = URL(string: text), ["https", "http"].contains(url.scheme?.lowercased()),
          url.host?.isEmpty == false, url.user == nil, url.password == nil else { return nil }
    return url
  }
}

/// The share extension assigns the id and date at capture time. Replaying
/// the same delivery after an interruption must never add a second row.
public struct SaveToVault: Request {
  public static let method = "vault.save"
  public static let maximumFileBytes = 25 << 20
  public typealias Reply = Done
  public let id: UUID
  public let url: String
  public let attachment: Attachment?
  public let title: String
  public let note: String
  public let savedAt: Date

  public init(url: String, title: String = "", note: String = "", savedAt: Date = Date()) {
    self.id = UUID()
    self.url = url
    self.attachment = nil
    self.title = title
    self.note = note
    self.savedAt = savedAt
  }

  /// Put the original bytes into the local content store before saving.
  public init(attachment: Attachment, id: UUID = UUID(), savedAt: Date = Date()) {
    self.id = id
    self.url = ""
    self.attachment = attachment
    self.title = ""
    self.note = ""
    self.savedAt = savedAt
  }
}

public struct EditVaultItem: Request {
  public static let method = "vault.edit"
  public typealias Reply = Done
  public let id: String
  public let title: String
  public let note: String

  public init(id: String, title: String, note: String) {
    self.id = id
    self.title = title
    self.note = note
  }
}

public struct DeleteVaultItem: Request {
  public static let method = "vault.delete"
  public typealias Reply = Done
  public let id: String
  public init(id: String) { self.id = id }
}

public struct SearchVault: Request {
  public static let method = "vault.search"
  public struct Reply: Codable, Sendable {
    public let items: [VaultItem]
    public let more: Bool
    public init(items: [VaultItem], more: Bool) { self.items = items; self.more = more }
  }

  public let query: String
  public let offset: Int
  public let limit: Int
  public init(query: String = "", offset: Int = 0, limit: Int = 25) {
    self.query = query
    self.offset = offset
    self.limit = limit
  }
}
