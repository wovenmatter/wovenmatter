import Foundation
import WovenProtocol

/// The write side of the library, used only on the write lane inside one
/// transaction. Everything a write must also do (stamps, the `changed`
/// counter, deletions spreading to rows that belong to the deleted one, saved
/// losers) happens here, in code. There are no triggers.
final class Writer {
  let db: Connection
  let machineID: String
  private(set) var clock: HybridClock
  private(set) var counter: Int64
  /// Another machine removed this one. Every later transaction is refused.
  private(set) var removed = false

  // Check existing tabs on open, then once per transaction that can strand one.
  private var checkTabOwners = true

  private init(db: Connection, machineID: String, clock: HybridClock, counter: Int64) {
    self.db = db
    self.machineID = machineID
    self.clock = clock
    self.counter = counter
  }

  /// Reads this machine's identity, creating it on first start, and makes
  /// sure the machine has its row.
  static func open(_ db: Connection, machineName: String, platform: MachinePlatform) throws -> Writer {
    let existing = try db.query("SELECT * FROM this_machine LIMIT 1").first
    let machineID = existing?.text("id") ?? UUID().uuidString.lowercased()
    if existing == nil { try db.run("INSERT INTO this_machine (id) VALUES (?)", [.text(machineID)]) }
    let writer = Writer(db: db, machineID: machineID,
                        clock: HybridClock(machine: machineID, last: existing?.text("clock") ?? ""),
                        counter: existing?.integer("changed") ?? 0)
    _ = try writer.transaction { writer in
      if try writer.row("machines", machineID) == nil {
        try writer.put("machines", id: machineID, ["name": .text(machineName), "platform": .text(platform.rawValue),
                                                 "created_at": .integer(Writer.now())])
      }
    }
    return writer
  }

  /// The library was told that another machine removed this one.
  static func wasRemoved(_ db: Connection) throws -> Bool {
    try db.query("SELECT removed FROM this_machine LIMIT 1").first?.bool("removed") ?? false
  }

  static func now() -> Int64 { Int64(Date().timeIntervalSince1970 * 1000) }

  /// Orders an action independently of later writes to its row.
  func nextStamp() -> String { clock.tick() }

  /// Runs `body` in one transaction. Returns its result, the counter after,
  /// and whether the counter moved. On failure the clock and counter go back.
  func transaction<T>(_ body: (Writer) throws -> T) throws -> (T, Int64, Bool) {
    guard !removed else { throw LibraryError(.closed, "This machine was removed from the library.") }
    let before = (clock, counter)
    do {
      let result = try db.transaction {
        let result = try body(self)
        if checkTabOwners && !removed { try releaseOrphanedTabs() }
        if clock.last != before.0.last || counter != before.1 {
          try db.run("UPDATE this_machine SET clock = ?, changed = ?", [.text(clock.last?.text ?? ""), .integer(counter)])
        }
        return result
      }
      checkTabOwners = false
      return (result, counter, counter != before.1)
    } catch {
      (clock, counter) = before
      removed = false
      throw error
    }
  }

  // MARK: Local writes

  func row(_ table: String, _ id: String) throws -> Row? {
    try db.query("SELECT * FROM \(table) WHERE id = ?", [.text(id)]).first
  }

  /// Writes columns of one synced row: inserts it, or updates the columns
  /// given. Returns the row's new stamp.
  @discardableResult
  func put(_ tableName: String, id: String, _ values: [String: SQLValue]) throws -> String {
    let table = try synced(tableName)
    let current = try row(table.name, id)
    if current?.bool("deleted") == true { throw LibraryError(.notFound, "\(tableName) \(id) was deleted.") }
    if table.rule == .appendOnly, current != nil { throw LibraryError(.invalid, "\(tableName) rows are never edited.") }
    if try hasDeletedParent(table, values.merging(current?.values(excluding: []) ?? [:]) { new, _ in new }) {
      throw LibraryError(.notFound, "What this \(tableName) row belongs to was deleted.")
    }
    let declared = Set(table.columns.map(\.name))
    var columns = values.filter { declared.contains($0.key) }
    // A navigation from a page still open at deletion must not reclaim it.
    if table.name == "browser_tabs", case .text(let owner)? = columns["session_id"], try tabOwnerDeleted(owner) {
      columns["session_id"] = .null
    }
    // Every row must travel in one sync message, so one too large is refused here.
    let whole = (current?.values(excluding: []) ?? [:]).merging(columns) { _, new in new }
    guard Self.size(of: whole) <= Self.maximumRowSize else {
      throw LibraryError(.invalid, "This \(tableName) row is too large to sync.")
    }
    let stamp = clock.tick(over: current?.text("stamp"))
    columns["stamp"] = .text(stamp)
    columns["changed"] = .integer(nextChanged())
    if table.keepsLoser {
      // This version has seen everything the one it was written on had seen,
      // and this write.
      columns[Seen.column] = Seen(current?[Seen.column]).merged(with: Seen([machineID: stamp])).value
    }
    if current == nil {
      columns["id"] = .text(id)
      try insert(table.name, columns, replacing: false)
      try derive(table.name, id: id, values: columns)
      if table.name == Self.deletedThreadsTable { try deleteSessions(ofThread: id) }
    } else {
      let names = Array(columns.keys)
      try db.run("UPDATE \(table.name) SET \(names.map { "\($0) = ?" }.joined(separator: ", ")) WHERE id = ?",
                 names.map { columns[$0]! } + [.text(id)])
    }
    return stamp
  }

  /// Deletes a synced row: it stays as a marker with its content cleared, so
  /// the deletion spreads. Rows that belong to it go too.
  func delete(_ tableName: String, id: String, sessionTree: Bool = false) throws {
    let table = try synced(tableName)
    if table.name == "machines" && id == machineID { throw LibraryError(.invalid, "A machine cannot remove itself.") }
    guard let current = try row(table.name, id), !current.bool("deleted") else { return }
    if let key = table.naturalKey {
      try put(table.name, id: id, Self.cleared(table, keeping: key))
      return
    }
    try writeMarker(table, id: id, stamp: clock.tick(over: current.text("stamp")), sessionTree: sessionTree)
    try cascade(from: table, id: id)
  }

  // MARK: Rows from other machines

  /// Applies one row received from another machine by its table's rule.
  /// Returns whether the library changed.
  @discardableResult
  func apply(_ incoming: SyncRow) throws -> Bool {
    let table = try synced(incoming.table)
    guard !removed else { return false }
    clock.observe(incoming.stamp)
    if !incoming.deleted, try hasDeletedParent(table, incoming.values) { return false }
    // A copy a machine saved before it heard of the deletion. Its session, whenever it comes, goes below.
    if !incoming.deleted, table.name == "channel_chats", try isDeletedThread(session: incoming.id) { return false }
    guard let local = try row(table.name, incoming.id) else {
      try store(table, incoming)
      if incoming.deleted { try cascade(from: table, id: incoming.id) }
      // Saved and deleted, so what of it comes later is refused and what came before goes.
      if !incoming.deleted, table.name == "sessions", try isDeletedThread(session: incoming.id) {
        try delete("sessions", id: incoming.id)
      }
      return true
    }
    let localStamp = local.text("stamp") ?? ""
    let localDeleted = local.bool("deleted")

    // A deletion is final: it beats every edit, made before or after it, and
    // the newest of two deletions wins.
    if localDeleted || incoming.deleted {
      guard incoming.deleted, !localDeleted || incoming.stamp > localStamp else { return false }
      try store(table, incoming)
      if !localDeleted { try cascade(from: table, id: incoming.id) }
      if table.name == "machines" && incoming.id == machineID {
        // Another machine removed this one while it was away.
        try db.run("UPDATE this_machine SET removed = 1")
        removed = true
      }
      return true
    }

    switch table.rule {
    case .local:
      return false
    case .appendOnly:
      // Two machines can save the same version for different reasons; every
      // library keeps the one that ranks first, so all end with the same row.
      guard table.name == Self.versionsTable,
            Self.reasonRank(incoming.values["reason"]) < Self.reasonRank(local["reason"]) else { return false }
      try store(table, incoming)
      return true
    case .newestWins:
      guard incoming.stamp > localStamp else { return false }
      try store(table, incoming)
      return true
    case .newestWinsKeepLoser(let history):
      // A write that has seen everything the other has was made on top of
      // it. Otherwise the two were edited apart: the newer is current, the
      // other is saved, and the current one keeps what both had seen, so
      // every library ends with the same row.
      let mine = Seen(local[Seen.column]), theirs = Seen(incoming.values[Seen.column])
      let merged = mine.merged(with: theirs)
      if incoming.stamp > localStamp {
        if !theirs.includes(mine) {
          try saveLoser(history, of: table, id: incoming.id, stamp: localStamp, values: local.values(excluding: Table.standardColumns))
        }
        try store(table, incoming, seen: merged)
        return true
      }
      var changed = false
      if incoming.stamp < localStamp, !mine.includes(theirs) {
        changed = try saveLoser(history, of: table, id: incoming.id, stamp: incoming.stamp, values: incoming.values)
      }
      if merged != mine {
        try db.run("UPDATE \(table.name) SET \(Seen.column) = ?, changed = ? WHERE id = ?",
                   [merged.value, .integer(nextChanged()), .text(incoming.id)])
        changed = true
      }
      return changed
    }
  }

  func setCursor(_ machineID: String, received: Int64) throws {
    try db.run("INSERT INTO sync_cursors (machine_id, received, received_at) VALUES (?, ?, ?) " +
               "ON CONFLICT(machine_id) DO UPDATE SET received = excluded.received, received_at = excluded.received_at",
               [.text(machineID), .integer(received), .integer(Self.now())])
  }

  // MARK: Helpers

  /// The largest row written, well inside the 64 MB a message may be once
  /// encoded as JSON.
  static let maximumRowSize = 16 << 20

  /// About how large a row is as it travels.
  static func size(of values: [String: SQLValue]) -> Int {
    values.values.reduce(64) { total, value in
      switch value {
      case .text(let text): total + text.utf8.count
      case .blob(let data): total + data.count * 4 / 3
      default: total + 16
      }
    }
  }

  private static let versionsTable = "artifact_versions"

  /// A version lost in a conflict ranks first, then one saved before a
  /// restore, then a checkpoint.
  private static func reasonRank(_ value: SQLValue?) -> Int {
    guard case .text(let reason) = value ?? .null else { return 0 }
    return ["conflict", "restore", "checkpoint"].firstIndex(of: reason) ?? 0
  }

  private func nextChanged() -> Int64 {
    counter += 1
    return counter
  }

  private func synced(_ name: String) throws -> Table {
    guard let table = Schema.byName[name], table.synced else {
      throw LibraryError(.invalid, "\(name) is not a synced table.")
    }
    return table
  }

  /// Stores a received row as it came, with a new local `changed`, and for a
  /// row kept with version history, `seen` as merged here.
  private func store(_ table: Table, _ incoming: SyncRow, seen: Seen? = nil) throws {
    var columns: [String: SQLValue] = [
      "id": .text(incoming.id),
      "stamp": .text(incoming.stamp),
      "changed": .integer(nextChanged()),
      "deleted": .integer(incoming.deleted ? 1 : 0),
    ]
    for column in table.columns { columns[column.name] = incoming.values[column.name] ?? column.fallback ?? .null }
    if let seen { columns[Seen.column] = seen.value }
    try insert(table.name, columns, replacing: true)
    // A tab can arrive after its owner's deletion. Give the correction its
    // own stamp, so even a peer that sent the stale owner hears about it.
    if table.name == "browser_tabs", !incoming.deleted, case .text(let owner)? = columns["session_id"],
       try tabOwnerDeleted(owner) {
      try put("browser_tabs", id: incoming.id, ["session_id": .null])
    }
    try derive(table.name, id: incoming.id, values: incoming.deleted ? nil : columns)
    if table.name == Self.deletedThreadsTable, !incoming.deleted { try deleteSessions(ofThread: incoming.id) }
    if table.name == "sessions" {
      // A remote start and a permanent deletion can sync in either order.
      if incoming.deleted, columns["tree_deleted"] == .integer(1) {
        try changeDescendants(of: incoming.id, archived: nil, at: 0)
      } else if !incoming.deleted, case .text(let parent) = columns["parent_id"],
                let manager = try row("sessions", parent), manager.bool("deleted"), manager.bool("tree_deleted") {
        try changeDescendants(of: parent, archived: nil, at: 0)
      }
    }
  }

  /// Keeps what is worked out from a row in step with it, in the same
  /// transaction: the Library's index of session items. `values` are the
  /// row's columns as written, nil when it is gone.
  private func derive(_ table: String, id: String, values: [String: SQLValue]?) throws {
    guard table == "session_items" else { return }
    try LibraryIndex.update(db, sessionItemID: id, values: values)
  }

  private func insert(_ table: String, _ columns: [String: SQLValue], replacing: Bool) throws {
    let names = Array(columns.keys)
    try db.run("INSERT \(replacing ? "OR REPLACE " : "")INTO \(table) (\(names.joined(separator: ", "))) " +
               "VALUES (\(names.map { _ in "?" }.joined(separator: ", ")))", names.map { columns[$0]! })
  }

  private func writeMarker(_ table: Table, id: String, stamp: String, sessionTree: Bool = false) throws {
    var columns: [(String, SQLValue)] = [("deleted", .integer(1)), ("stamp", .text(stamp)), ("changed", .integer(nextChanged()))]
    columns += table.columns.map { column in
      (column.name, sessionTree && column.name == "tree_deleted" ? .integer(1) : column.fallback ?? .null)
    }
    try db.run("UPDATE \(table.name) SET \(columns.map { "\($0.0) = ?" }.joined(separator: ", ")) WHERE id = ?",
               columns.map(\.1) + [.text(id)])
  }

  /// A natural-key row's columns, emptied except for its key.
  private static func cleared(_ table: Table, keeping key: [String]) -> [String: SQLValue] {
    Dictionary(uniqueKeysWithValues: table.columns.filter { !key.contains($0.name) }.map { ($0.name, $0.fallback ?? .null) })
  }

  /// Removes what belongs to a deleted row. Append-only rows are dropped
  /// here (and refused if they arrive later); natural-key rows are emptied;
  /// other rows become markers.
  private func cascade(from parent: Table, id: String) throws {
    if parent.name == "sessions" || parent.name == "channels" { checkTabOwners = true }
    for child in Schema.synced {
      for link in child.parents where link.table == parent.name {
        let rows = try db.query("SELECT id, stamp FROM \(child.name) WHERE \(link.column) = ? AND deleted = 0", [.text(id)])
        for row in rows {
          guard let childID = row.text("id") else { continue }
          if child.rule == .appendOnly {
            try db.run("DELETE FROM \(child.name) WHERE id = ?", [.text(childID)])
            try derive(child.name, id: childID, values: nil)
          } else if let key = child.naturalKey {
            var columns = Self.cleared(child, keeping: key)
            columns["stamp"] = .text(clock.tick(over: row.text("stamp")))
            columns["changed"] = .integer(nextChanged())
            let names = Array(columns.keys)
            try db.run("UPDATE \(child.name) SET \(names.map { "\($0) = ?" }.joined(separator: ", ")) WHERE id = ?",
                       names.map { columns[$0]! } + [.text(childID)])
            continue
          } else {
            try writeMarker(child, id: childID, stamp: clock.tick(over: row.text("stamp")))
          }
          try cascade(from: child, id: childID)
        }
      }
    }
  }

  /// Keep the address and loopback machine. Only a permanent deletion releases
  /// a tab: its chat might not have synced yet, or might still be in Trash.
  private func releaseOrphanedTabs() throws {
    let tabs = try db.query("SELECT id, session_id FROM browser_tabs WHERE deleted = 0 AND session_id IS NOT NULL")
    for tab in tabs {
      guard let id = tab.text("id"), let owner = tab.text("session_id"), try tabOwnerDeleted(owner) else { continue }
      try put("browser_tabs", id: id, ["session_id": .null])
    }
  }

  private func tabOwnerDeleted(_ owner: String) throws -> Bool {
    guard owner != BrowserTab.outsideOwner else { return false }
    // A channel strip outlives its host-specific sessions, which go on a move.
    let parts = owner.split(separator: ":")
    if parts.count == 3, parts[0] == "channel" {
      let channel = String(parts[1])
      if try row("channels", channel)?.bool("deleted") == true { return true }
      guard let thread = Int(parts[2]) else { return false }
      return try isDeletedThread(channel, thread)
    }
    return try row("sessions", owner)?.bool("deleted") == true
  }

  private static let deletedThreadsTable = "deleted_channel_threads"

  /// The deletion of channel `channelID`'s thread `conversationID` is recorded here: no copy of it
  /// is saved again, under any machine's session.
  func isDeletedThread(_ channelID: String, _ conversationID: Int) throws -> Bool {
    try row(Self.deletedThreadsTable, Library.deletedThreadID(channelID, conversationID)) != nil
  }

  /// `session` holds such a thread. A channel chat's session id, `channel:<stint>:<channel>:<conversation>`,
  /// says so by itself, whichever of its rows are here.
  private func isDeletedThread(session: String) throws -> Bool {
    guard session.hasPrefix("channel:") else { return false }
    return try row(Self.deletedThreadsTable, session.split(separator: ":").suffix(2).joined(separator: ":")) != nil
  }

  /// Every session that holds a deleted thread goes, on whichever machine it was.
  private func deleteSessions(ofThread id: String) throws {
    checkTabOwners = true
    for session in try db.query("""
      SELECT id FROM sessions WHERE id > 'channel:' AND id < 'channel;' AND substr(id, -length(?1) - 1) = ':' || ?1 AND deleted = 0
      """, [.text(id)]) {
      if let session = session.text("id") { try delete("sessions", id: session) }
    }
  }

  private func hasDeletedParent(_ table: Table, _ values: [String: SQLValue]) throws -> Bool {
    for link in table.parents {
      guard case .text(let parentID) = values[link.column] ?? .null else { continue }
      if try row(link.table, parentID)?.bool("deleted") == true { return true }
    }
    return false
  }

  /// Saves the losing side of two writes made apart into version history.
  /// Its id and stamp come from the loser, so every machine that resolves
  /// the same conflict saves the same row.
  @discardableResult
  func saveLoser(_ historyName: String, of table: Table, id: String, stamp: String,
                 values: [String: SQLValue], reason: String = "conflict") throws -> Bool {
    let history = try synced(historyName)
    let versionID = "\(id):\(stamp)"
    let existing = try row(history.name, versionID)
    guard existing.map({ Self.reasonRank(.text(reason)) < Self.reasonRank($0["reason"]) }) ?? true,
          let link = history.parents.first(where: { $0.table == table.name }) else {
      return false
    }
    var columns: [String: SQLValue] = [
      "id": .text(versionID), "stamp": .text(stamp), "changed": .integer(nextChanged()), "deleted": .integer(0),
      link.column: .text(id), "version_stamp": .text(stamp),
      "saved_at": .integer(Stamp(text: stamp)?.time ?? 0), "reason": .text(reason),
    ]
    for column in history.columns where columns[column.name] == nil {
      columns[column.name] = values[column.name] ?? column.fallback ?? .null
    }
    try insert(history.name, columns, replacing: existing != nil)
    return true
  }
}

/// What a version of a row kept with version history had seen: for each
/// machine, the latest stamp of that machine's that the version includes.
private struct Seen: Equatable {
  static let column = "seen"

  private(set) var stamps: [String: String]

  init(_ stamps: [String: String]) {
    self.stamps = stamps
  }

  init(_ value: SQLValue?) {
    guard case .text(let text) = value ?? .null,
          let stamps = try? JSONDecoder().decode([String: String].self, from: Data(text.utf8)) else {
      self.init([:])
      return
    }
    self.init(stamps)
  }

  /// The column's value. Keys are sorted, so equal records are equal text.
  var value: SQLValue {
    let encoder = JSONEncoder()
    encoder.outputFormatting = .sortedKeys
    return .text(String(decoding: (try? encoder.encode(stamps)) ?? Data("{}".utf8), as: UTF8.self))
  }

  /// This version has seen everything `other` has.
  func includes(_ other: Seen) -> Bool {
    other.stamps.allSatisfy { machine, stamp in (stamps[machine] ?? "") >= stamp }
  }

  func merged(with other: Seen) -> Seen {
    Seen(stamps.merging(other.stamps) { max($0, $1) })
  }
}
