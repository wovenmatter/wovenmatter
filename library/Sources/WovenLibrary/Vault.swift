import Foundation
import WovenProtocol

extension Library {
  public func saveToVault(_ request: SaveToVault) async throws {
    let url = request.url.trimmingCharacters(in: .whitespacesAndNewlines)
    if let file = request.attachment {
      guard url.isEmpty, !file.name.isEmpty, file.name != ".", file.name != "..", file.name.utf8.count <= 255,
            !file.name.contains(where: { "/\\\0".contains($0) || $0.isNewline }),
            !file.mimeType.isEmpty, file.mimeType.utf8.count <= 255, !file.mimeType.contains(where: { $0.isWhitespace || $0 == "\0" }),
            file.size >= 0, file.size <= SaveToVault.maximumFileBytes else {
        throw LibraryError(.invalid, "Use a valid file up to 25 MiB.")
      }
    } else if VaultItem.webURL(url) == nil {
      throw LibraryError(.invalid, "Enter an http or https link.")
    }
    let fields = try Self.vaultFields(request.title, request.note)
    let id = request.id.uuidString.lowercased()
    try await write { writer in
      // Also recognize a tombstone, so retrying a share after removal
      // cannot bring it back. A fresh share has its own id.
      guard try writer.row("vault", id) == nil, try writer.row("vault_receipts", id) == nil else { return }
      var values = fields
      let saved = Self.millis(max(min(request.savedAt, Date()), Date(timeIntervalSince1970: 0)))
      values["saved_at"] = .integer(saved)
      // Deduplicate files by their bytes, even if the original was renamed.
      let match: String
      if let file = request.attachment {
        guard try writer.db.query("SELECT size FROM files WHERE digest = ?", [.text(file.digest)]).first?.integer("size") == file.size else {
          throw LibraryError(.notFound, "Save the file on this device first.")
        }
        match = "digest"
      } else {
        match = "url"
      }
      // Saving again brings the item to the top without replacing notes.
      if let row = try writer.db.query(
        "SELECT * FROM vault WHERE deleted = 0 AND \(match) = ? ORDER BY saved_at DESC, id DESC LIMIT 1",
        [.text(request.attachment?.digest ?? url)]
      ).first, let existing = row.text("id") {
        // A duplicate keeps the earlier item's ID. Record this delivery in
        // the same transaction, even if there is no newer date to apply.
        try writer.db.run("INSERT INTO vault_receipts (id) VALUES (?)", [.text(id)])
        guard saved > (row.integer("saved_at") ?? 0) else { return }
        for key in ["title", "note"] where row.text(key)?.isEmpty == false { values[key] = nil }
        try writer.put("vault", id: existing, values)
      } else {
        values["url"] = .text(url)
        if let file = request.attachment {
          values["digest"] = .text(file.digest)
          values["file_name"] = .text(file.name)
          values["mime_type"] = .text(file.mimeType)
          values["size"] = .integer(file.size)
        }
        try writer.put("vault", id: id, values)
      }
    }
  }

  public func editVaultItem(_ request: EditVaultItem) async throws {
    let values = try Self.vaultFields(request.title, request.note)
    try await write { writer in
      guard try writer.row("vault", request.id)?.bool("deleted") == false else {
        throw LibraryError(.notFound, "This item is no longer in Vault.")
      }
      try writer.put("vault", id: request.id, values)
    }
  }

  public func deleteVaultItem(_ id: String) async throws {
    try await write { writer in try writer.delete("vault", id: id) }
  }

  /// A tool may only read content referenced by a live Vault item.
  public func vaultAttachment(id: String) async throws -> Attachment {
    try await read { db in
      guard let row = try db.query("SELECT * FROM vault WHERE id = ? AND deleted = 0", [.text(id)]).first,
            let file = Self.vaultAttachment(row) else {
        throw LibraryError(.notFound, "No saved file with that Vault ID.")
      }
      return file
    }
  }

  private static func vaultAttachment(_ row: Row) -> Attachment? {
    guard let name = row.text("file_name"), !name.isEmpty, let digest = row.text("digest"), !digest.isEmpty,
          let size = row.integer("size"), size >= 0, size <= SaveToVault.maximumFileBytes else { return nil }
    return Attachment(name: name, mimeType: row.text("mime_type") ?? "", digest: digest, size: size)
  }

  /// Phones cannot serve incoming file requests. Their handoff sends
  /// newly saved content to each linked machine, separately from row sync.
  public func vaultFiles(after: Int64) async throws -> [(digest: String, changed: Int64)] {
    try await read { db in
      try db.query("""
        SELECT v.digest, v.changed FROM vault v JOIN files f ON f.digest = v.digest
        WHERE v.deleted = 0 AND v.changed > ? ORDER BY v.changed
        """, [.integer(after)]).compactMap { row in
        guard let digest = row.text("digest"), let changed = row.integer("changed") else { return nil }
        return (digest, changed)
      }
    }
  }

  private static func vaultFields(_ title: String, _ note: String) throws -> [String: SQLValue] {
    guard title.utf8.count <= 2048, note.utf8.count <= 16384, !title.contains("\0"), !note.contains("\0") else {
      throw LibraryError(.invalid, "Use a shorter title or note without null characters.")
    }
    return ["title": .text(title.trimmingCharacters(in: .whitespacesAndNewlines)),
            "note": .text(note.trimmingCharacters(in: .whitespacesAndNewlines))]
  }

  // A person looking for a tweet or a YouTube video need not know
  // which of the site's domains the sharing app chose.
  private static func sourceNames(_ url: String) -> String {
    switch URL(string: url)?.host?.lowercased() {
    case "x.com", "www.x.com", "twitter.com", "www.twitter.com", "mobile.twitter.com": "Twitter X tweet"
    case "youtu.be", "youtube.com", "www.youtube.com", "m.youtube.com": "YouTube video"
    default: ""
    }
  }

  public func searchVault(_ request: SearchVault) async throws -> SearchVault.Reply {
    let limit = min(50, max(1, request.limit))
    // Fold in Swift for the same Unicode matching on every host. Stop
    // reading at the first match past this page.
    let terms = request.query.split(whereSeparator: \.isWhitespace)
    guard terms.count <= 64, request.query.utf8.count <= 8192 else {
      throw LibraryError(.invalid, "Use a shorter search.")
    }
    return try await read { db in
      var skip = max(0, request.offset)
      var items: [VaultItem] = []
      var more = false
      try db.query("SELECT * FROM vault WHERE deleted = 0 ORDER BY saved_at DESC, id DESC") { row in
        let url = row.text("url") ?? "", title = row.text("title") ?? "", note = row.text("note") ?? ""
        let file = Self.vaultAttachment(row)
        if !terms.isEmpty {
          let source = file.map { "file \($0.name) \($0.mimeType)" } ?? Self.sourceNames(url)
          let text = [title, note, url, url.removingPercentEncoding ?? "", source].joined(separator: "\n")
          guard terms.allSatisfy({ text.range(of: $0, options: [.caseInsensitive, .diacriticInsensitive]) != nil })
          else { return true }
        }
        if skip > 0 { skip -= 1; return true }
        if items.count == limit { more = true; return false }
        let saved = Date(timeIntervalSince1970: Double(row.integer("saved_at") ?? 0) / 1000)
        items.append(VaultItem(id: row.text("id") ?? "", url: url, attachment: file, title: title, note: note, savedAt: saved))
        return true
      }
      return SearchVault.Reply(items: items, more: more)
    }
  }
}
