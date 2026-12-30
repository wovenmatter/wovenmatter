import Foundation
import WovenProtocol

/// The Library's index: one row for each link, image and file in a message
/// the person sent or an agent sent them. The writer keeps it in step with
/// `session_items` in the same transaction as each item it saves, receives
/// or removes, so every library indexes every chat it holds. It is worked
/// out from the transcript, which already syncs, so it never syncs itself.
enum LibraryIndex {
  static let table = "library_items"

  struct Entry {
    var kind: LibraryItemKind
    var title: String
    var url: String?
    var attachment: Attachment?
  }

  /// What one session item adds: a message's attachments, then the links in
  /// its text. Only the person's own messages and the agents' replies count;
  /// a message one agent or channel sent another, a schedule's or a goal's
  /// prompt, tool calls, visual replies and notices do not.
  static func entries(kind: String, body: String, author: String?) -> [Entry] {
    guard kind == "userMessage" || kind == "assistantMessage",
          let content = try? Wire.decoder.decode(ItemContent.self, from: Data(body.utf8)) else { return [] }
    let text: String, attachments: [Attachment]
    switch content {
    case .userMessage(let message, let sent, _):
      // A message with an author came from someone other than the person.
      guard author == nil else { return [] }
      (text, attachments) = (message, sent)
    case .assistantMessage(let message, let handed):
      // The files an agent or channel handed back (`send_file`).
      (text, attachments) = (message, handed)
    default:
      return []
    }
    let files = attachments.map { attachment in
      Entry(kind: attachment.mimeType.lowercased().hasPrefix("image/") ? .image : .file,
            title: attachment.name, url: nil, attachment: attachment)
    }
    return files + LibraryLinks.links(in: text).map { Entry(kind: .link, title: $0.title, url: $0.url, attachment: nil) }
  }

  /// Indexes one session item as it now stands in the library: `values` are
  /// its columns, nil when it was removed.
  static func update(_ db: Connection, sessionItemID: String, values: [String: SQLValue]?) throws {
    try db.run("DELETE FROM library_items WHERE session_item_id = ?", [.text(sessionItemID)])
    guard let values, case .text(let sessionID) = values["session_id"] ?? .null,
          case .text(let kind) = values["kind"] ?? .null, case .text(let body) = values["body"] ?? .null else { return }
    let author: String? = if case .text(let author) = values["author"] ?? .null { author } else { nil }
    let sequence: Int64 = if case .integer(let sequence) = values["sequence"] ?? .null { sequence } else { 0 }
    let sentAt: Int64 = if case .integer(let at) = values["created_at"] ?? .null { at } else { 0 }
    for (index, entry) in entries(kind: kind, body: body, author: author).enumerated() {
      let attachment = try entry.attachment.map { SQLValue.text(String(decoding: try Wire.encoder.encode($0), as: UTF8.self)) }
      try db.run("""
        INSERT OR REPLACE INTO library_items
        (id, session_id, session_item_id, sequence, from_person, kind, title, url, attachment, sent_at)
        VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
        """, [.text("\(sessionItemID):\(index)"), .text(sessionID), .text(sessionItemID), .integer(sequence),
              .integer(kind == "userMessage" ? 1 : 0), .text(entry.kind.rawValue), .text(entry.title),
              entry.url.map(SQLValue.text) ?? .null, attachment ?? .null, .integer(sentAt)])
    }
  }

  /// Fills a new, empty index from every message the library holds, as an
  /// SQL index is filled when it is created.
  static func build(_ db: Connection) throws {
    try db.transaction {
      var messages: [(String, [String: SQLValue])] = []
      try db.query("""
        SELECT id, session_id, sequence, kind, body, author, created_at FROM session_items
        WHERE deleted = 0 AND kind IN ('userMessage', 'assistantMessage')
        """) { row in
        messages.append((row.text("id") ?? "", row.values(excluding: ["id"])))
        // Written in batches, so a long history is not held in memory at once.
        if messages.count == 500 {
          for (id, values) in messages { try update(db, sessionItemID: id, values: values) }
          messages.removeAll(keepingCapacity: true)
        }
        return true
      }
      for (id, values) in messages { try update(db, sessionItemID: id, values: values) }
    }
  }
}

extension Library {
  /// One page of Library items matching `request`, with every place and
  /// runtime that has items for the filters.
  public func libraryItems(_ request: ListLibraryItems) async throws -> LibraryItemsPage {
    try await read { db in
      var conditions = ["1 = 1"]
      var values: [SQLValue] = []
      if let fromPerson = request.fromPerson {
        conditions.append("li.from_person = ?")
        values.append(.integer(fromPerson ? 1 : 0))
      }
      if let kinds = request.kinds {
        conditions.append(Self.oneOf("li.kind", kinds.map(\.rawValue), &values))
      }
      if let runtimes = request.runtimes {
        conditions.append(Self.oneOf("s.runtime", runtimes.map(\.rawValue), &values))
      }
      // A chat's project is its folder's, resolved through any joins.
      let map = try ProjectMap(db)
      if let places = request.places {
        var any: [String] = []
        for place in places {
          guard let projectID = place.projectID else {
            any.append("s.runtime = 'channels'")
            continue
          }
          // A project chosen before it joined another stands for the one it joined.
          let chosen = map.live(projectID)
          let filed = map.ids.filter { map.live($0) == chosen && chosen != nil }
          let inPlace = projectID.isEmpty
            ? "NOT (" + Self.oneOf("COALESCE(f.project_id, '')", map.ids.filter { map.live($0) != nil }, &values) + ")"
            : Self.oneOf("f.project_id", filed, &values)
          any.append("(s.runtime <> 'channels' AND \(inPlace))")
        }
        conditions.append(any.isEmpty ? "0" : "(" + any.joined(separator: " OR ") + ")")
      }
      if let since = request.since {
        conditions.append("li.sent_at >= ?")
        values.append(.integer(Self.millis(since)))
      }
      let search = request.search.trimmingCharacters(in: .whitespacesAndNewlines)
      if !search.isEmpty {
        // Each word somewhere in the title, the address or the chat's title.
        for word in search.split(whereSeparator: \.isWhitespace) {
          let pattern = "%" + word.replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "%", with: "\\%").replacingOccurrences(of: "_", with: "\\_") + "%"
          conditions.append("(li.title LIKE ? ESCAPE '\\' OR li.url LIKE ? ESCAPE '\\' OR \(SessionTitle.selection) LIKE ? ESCAPE '\\')")
          values += [.text(pattern), .text(pattern), .text(pattern)]
        }
      }
      let order = request.oldestFirst ? "ASC" : "DESC"
      let limit = min(max(1, request.limit), 500), offset = max(0, request.offset)
      let rows = try db.query("""
        SELECT li.*, \(SessionTitle.selection) AS session_title, s.machine_id, s.runtime, f.project_id,
          b.channel_id, b.conversation_id, b.kind AS chat_kind
        FROM library_items li
        JOIN sessions s ON s.id = li.session_id AND s.deleted = 0
        LEFT JOIN folders f ON f.id = s.folder_id AND f.deleted = 0
        LEFT JOIN channel_chats b ON b.id = s.id AND b.deleted = 0
        WHERE \(conditions.joined(separator: " AND "))
        ORDER BY li.sent_at \(order), li.session_id \(order), li.sequence \(order), li.rowid \(order)
        LIMIT ? OFFSET ?
        """, values + [.integer(Int64(limit + 1)), .integer(Int64(offset))])
      let items = rows.prefix(limit).map { Self.libraryItem($0, map) }

      // The choices, from every session with items, whatever the filters.
      var places: [LibraryPlace] = [], projects: [LibraryProject] = [], runtimes: [RuntimeKind] = []
      for row in try db.query("""
        SELECT s.runtime, f.project_id
        FROM sessions s LEFT JOIN folders f ON f.id = s.folder_id AND f.deleted = 0
        WHERE s.deleted = 0 AND s.id IN (SELECT DISTINCT session_id FROM library_items)
        GROUP BY s.runtime, f.project_id
        """) {
        let runtime = RuntimeKind(rawValue: row.text("runtime") ?? "")
        if !runtimes.contains(runtime) { runtimes.append(runtime) }
        let projectID = row.text("project_id").flatMap(map.live) ?? ""
        let place = runtime == .channels ? LibraryPlace.channels : LibraryPlace(projectID: projectID)
        guard !places.contains(place) else { continue }
        places.append(place)
        if !projectID.isEmpty, runtime != .channels {
          projects.append(LibraryProject(id: projectID, name: map.names[projectID] ?? ""))
        }
      }
      return LibraryItemsPage(items: items, more: rows.count > limit, places: places, projects: projects,
                              runtimes: runtimes)
    }
  }

  private static func oneOf(_ column: String, _ options: [String], _ values: inout [SQLValue]) -> String {
    guard !options.isEmpty else { return "0" }
    values += options.map(SQLValue.text)
    return "\(column) IN (\(options.map { _ in "?" }.joined(separator: ", ")))"
  }

  private static func libraryItem(_ row: Row, _ map: ProjectMap) -> LibraryItem {
    let sessionItemID = row.text("session_item_id") ?? ""
    let channel = row.text("chat_kind").flatMap(SavedChannelChat.Kind.init(rawValue:)).map { kind in
      LibraryChannelChat(channelID: row.text("channel_id") ?? "",
                     conversationID: Int(row.integer("conversation_id") ?? 0), kind: kind,
                     entry: channelEntry(sessionItemID))
    }
    return LibraryItem(
      id: row.text("id") ?? "", sessionID: row.text("session_id") ?? "", sessionItemID: sessionItemID,
      sequence: Int(row.integer("sequence") ?? 0), sessionTitle: row.text("session_title") ?? "",
      machineID: row.text("machine_id") ?? "", runtime: RuntimeKind(rawValue: row.text("runtime") ?? ""),
      projectID: row.text("project_id").flatMap(map.live), channel: channel, fromPerson: row.bool("from_person"),
      kind: LibraryItemKind(rawValue: row.text("kind") ?? "") ?? .file, title: row.text("title") ?? "",
      url: row.text("url"),
      attachment: row.text("attachment").flatMap { try? Wire.decoder.decode(Attachment.self, from: Data($0.utf8)) },
      sentAt: row.date("sent_at"))
  }

  /// The channels runtime's entry a channel chat's item was saved from:
  /// the item's id ends with it (`…:12`, or `…:12.1` for the second item of entry 12).
  static func channelEntry(_ sessionItemID: String) -> Int? {
    guard let last = sessionItemID.split(separator: ":").last else { return nil }
    return Int(last.split(separator: ".").first ?? "")
  }
}
