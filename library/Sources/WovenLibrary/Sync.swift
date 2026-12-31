import Foundation
import WovenProtocol

extension Library {
  /// The sessions whose rows, titles, items or links were written after `after`, unless
  /// there are more than `limit` of them.
  public func sessionsChanged(after: Int64, limit: Int) async throws -> [String]? {
    try await read { db in
      let ids = try db.query(Self.changedSessions, [.integer(after), .integer(Int64(limit) + 1)]).compactMap { $0.text("id") }
      return ids.count > limit ? nil : ids
    }
  }

  /// Asked for each subscriber as sessions, titles, items or links change.
  /// Left to choose, SQLite reads each whole table in the order of its ids, so
  /// the indexes are named. Each is read only until there are enough sessions,
  /// which can have several titles, items and links each.
  static let changedSessions = """
    SELECT id FROM (
      SELECT * FROM (SELECT DISTINCT session_id AS id FROM session_items INDEXED BY session_items_changed WHERE changed > ?1 LIMIT ?2)
      UNION SELECT * FROM (SELECT id FROM sessions INDEXED BY sessions_changed WHERE changed > ?1 LIMIT ?2)
      UNION SELECT * FROM (SELECT DISTINCT session_id FROM session_titles INDEXED BY session_titles_changed WHERE changed > ?1 AND deleted = 0 LIMIT ?2)
      UNION SELECT * FROM (SELECT DISTINCT session_id FROM pull_requests INDEXED BY pull_requests_changed WHERE changed > ?1 LIMIT ?2)
    ) LIMIT ?2
    """

  /// The synced tables with a row whose `changed` is above `after`, read
  /// through each table's `changed` index.
  public func tablesChanged(after: Int64) async throws -> [String] {
    try await read { db in
      try Schema.synced.filter { table in
        try !db.query("SELECT 1 FROM \(table.name) WHERE changed > ? LIMIT 1", [.integer(after)]).isEmpty
      }.map(\.name)
    }
  }

  /// Rows of every synced table whose `changed` is above `after`, in
  /// `changed` order: what another machine asks for when it pulls. At most
  /// `limit` rows, and no more after their size reaches `byteBudget`.
  public func pull(after: Int64, limit: Int = 500, byteBudget: Int = 8 << 20) async throws -> SyncPage {
    let limit = max(1, limit)
    return try await read { db in
      // Only which rows come next is read across every table, through each
      // table's `changed` index; each row is then read whole, in order,
      // until the budget is spent.
      let order = Schema.synced.map {
        "SELECT * FROM (SELECT '\($0.name)' AS name, id, changed FROM \($0.name) WHERE changed > ?1 ORDER BY changed LIMIT ?2)"
      }.joined(separator: " UNION ALL ") + " ORDER BY changed LIMIT ?2"
      let next = try db.query(order, [.integer(after), .integer(Int64(limit) + 1)])
      var page: [SyncRow] = []
      var cursor = after
      var bytes = 0
      for entry in next.prefix(limit) {
        if !page.isEmpty && bytes >= byteBudget { break }
        guard let table = Schema.byName[entry.text("name") ?? ""], let id = entry.text("id"),
              let row = try db.query("SELECT \(table.syncSelection) FROM \(table.name) WHERE id = ?", [.text(id)]).first else { continue }
        let synced = SyncRow(row, table: table.name)
        page.append(synced)
        cursor = entry.integer("changed") ?? cursor
        bytes += synced.approximateSize
      }
      return SyncPage(rows: page, next: cursor, more: page.count < next.count)
    }
  }

  /// Applies a page pulled from `machineID` and records how far this library
  /// has received from it, in one transaction. Returns how many rows changed
  /// the library.
  @discardableResult
  public func apply(_ page: SyncPage, from machineID: String) async throws -> Int {
    try await write { writer in
      var changed = 0
      for row in page.rows where try writer.apply(row) { changed += 1 }
      try writer.setCursor(machineID, received: page.next)
      return changed
    }
  }

  /// How far this library has received `machineID`'s rows.
  public func cursor(for machineID: String) async throws -> Int64 {
    try await read { db in
      try db.query("SELECT received FROM sync_cursors WHERE machine_id = ?", [.text(machineID)]).first?.integer("received") ?? 0
    }
  }

  /// When this library last received rows from `machineID`, or nil if never.
  public func lastReceived(from machineID: String) async throws -> Date? {
    try await read { db in
      try db.query("SELECT received_at FROM sync_cursors WHERE machine_id = ?", [.text(machineID)]).first?
        .integer("received_at").map { Date(timeIntervalSince1970: Double($0) / 1000) }
    }
  }

  // MARK: Over a connection

  /// Compare in one read, without loading either side's message bodies.
  public func missing(_ keys: [SyncKey]) async throws -> [Int] {
    try await read { db in
      try keys.indices.filter { index in
        let key = keys[index]
        guard let table = Schema.byName[key.table], table.synced else {
          throw LibraryError(.invalid, "Unknown synced table.")
        }
        let columns = table.allColumns.contains { $0.name == "seen" } ? "stamp, deleted, seen" : "stamp, deleted"
        guard let row = try db.query("SELECT \(columns) FROM \(table.name) WHERE id = ?", [.text(key.id)]).first else {
          return true
        }
        return row.text("stamp") != key.stamp || row.bool("deleted") != key.deleted || row["seen"] != (key.seen ?? .null)
      }
    }
  }

  /// Pulls everything past this library's cursor for `machineID` from that
  /// machine's server, a page at a time, until nothing is left.
  public func pull(from client: Client, machineID: String) async throws {
    while true {
      try Task.checkCancellation()
      let after = try await cursor(for: machineID)
      let summary = try await client.call(SyncIndex(after: after), timeout: .seconds(60))
      let needed = Set(try await missing(summary.keys))
      let page: SyncPage
      if needed.isEmpty {
        page = SyncPage(rows: [], next: summary.next, more: summary.more)
      } else {
        let known = summary.keys.indices.compactMap { needed.contains($0) ? nil : summary.keys[$0] }
        page = try await client.call(SyncPull(after: after, known: known), timeout: .seconds(180))
      }
      try Task.checkCancellation()
      try await apply(page, from: machineID)
      if !page.more { return }
    }
  }

  /// Hands a server this library's rows past the cursor the server keeps for
  /// it, a page at a time: how a device's rows reach a server, since nothing
  /// can connect to a device. Only a device's connection may. A cursor
  /// ahead of this library's counter (a library older than what the server
  /// last received from it, such as one restored from a backup) means the
  /// server has not seen this state: everything is handed over again, which
  /// changes nothing the server already holds, and the cursor comes back in step.
  @discardableResult
  public func push(to client: Client) async throws -> Int {
    var sent = 0
    var cursor = try await client.call(SyncCursor())
    if cursor > changed { cursor = 0 }
    while true {
      try Task.checkCancellation()
      var page = try await pull(after: cursor, byteBudget: 1 << 20)
      if page.rows.isEmpty { return sent }
      let needed = Set(try await client.call(SyncOffer(summary: SyncSummary(page))))
      guard needed.allSatisfy(page.rows.indices.contains) else { throw ConnectionClosed() }
      if !needed.isEmpty {
        page.rows = page.rows.indices.compactMap { needed.contains($0) ? page.rows[$0] : nil }
        try Task.checkCancellation()
        _ = try await client.call(SyncPush(page: page))
        sent += page.rows.count
      }
      cursor = page.next
      if !page.more { return sent }
    }
  }

  /// Writes columns of a synced row by its table's rule. The typed
  /// operations are built on this; areas without typed operations yet use it.
  @discardableResult
  public func put(_ table: String, id: String, _ values: [String: SQLValue]) async throws -> String {
    try await write { try $0.put(table, id: id, values) }
  }

  /// Deletes a synced row everywhere, and whatever belongs to it. A row of a
  /// natural-key table (a setting, a sealed secret) is unset instead: its
  /// value is cleared with a new stamp, and it can be set again.
  public func delete(_ table: String, id: String) async throws {
    try await write { try $0.delete(table, id: id) }
  }

  /// Writes rows of one synced table, then deletes (or, in a natural-key
  /// table, unsets) others, all in one transaction.
  public func put(_ table: String, rows: [(id: String, values: [String: SQLValue])], deleting: [String] = []) async throws {
    try await write { writer in
      for row in rows { try writer.put(table, id: row.id, row.values) }
      for id in deleting { try writer.delete(table, id: id) }
    }
  }

  /// Every live row of a synced table.
  public func rows(_ table: String) async throws -> [SyncRow] {
    guard let declared = Schema.byName[table], declared.synced else { throw LibraryError(.invalid, "\(table) is not synced.") }
    return try await read { db in
      try db.query("SELECT \(declared.syncSelection) FROM \(declared.name) WHERE deleted = 0 ORDER BY id")
        .map { SyncRow($0, table: declared.name) }
    }
  }

  /// A synced row as stored here, with its standard columns, or nil.
  public func row(_ table: String, id: String) async throws -> SyncRow? {
    guard let declared = Schema.byName[table], declared.synced else { throw LibraryError(.invalid, "\(table) is not synced.") }
    return try await read { db in
      try db.query("SELECT \(declared.syncSelection) FROM \(declared.name) WHERE id = ?", [.text(id)]).first.map { SyncRow($0, table: declared.name) }
    }
  }

  /// Every live row of a synced table whose `column` equals `value`.
  public func rows(_ table: String, where column: String, is value: SQLValue) async throws -> [SyncRow] {
    guard let declared = Schema.byName[table], declared.synced,
          declared.allColumns.contains(where: { $0.name == column }) else {
      throw LibraryError(.invalid, "\(table).\(column) is not a synced column.")
    }
    return try await read { db in
      try db.query("SELECT \(declared.syncSelection) FROM \(declared.name) WHERE \(column) = ? AND deleted = 0 ORDER BY id", [value])
        .map { SyncRow($0, table: declared.name) }
    }
  }
}

private extension Table {
  /// Only the declared columns are part of the sync shape.
  var syncSelection: String { allColumns.map(\.name).joined(separator: ", ") }
}

extension SyncRow {
  /// A stored row as it travels, without the local `changed` counter.
  init(_ row: Row, table: String) {
    self.init(table: table, id: row.text("id") ?? "", stamp: row.text("stamp") ?? "", deleted: row.bool("deleted"),
              values: row.values(excluding: Table.standardColumns))
  }

  var approximateSize: Int {
    id.utf8.count + stamp.utf8.count + Writer.size(of: values)
  }
}
