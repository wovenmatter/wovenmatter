import Foundation
import SQLite3
import Synchronization

/// Pi Durable's store on this device, kept as a machine's Pi Durable keeps it (`default-agent`):
/// one SQLite file, `pi-durable.sqlite`, with each conversation's stock SDK tables under its own
/// prefix, `s` and its identifier without dashes, and `woven_usage` for its compaction summaries.
/// Each open conversation has a connection of its own, used on a thread of its own, so a wait
/// for another conversation's write never holds the main actor.
final class PiDurableConnection: @unchecked Sendable {
  static let file = "pi-durable.sqlite"
  /// How long a statement waits for another connection's write.
  static let busyTimeout: Int32 = 5_000
  /// The conversations open in this process: the SDK allows one writer per conversation.
  private static let open = Mutex<Set<String>>([])

  let prefix: String
  private let conversation: String
  private let queue = DispatchQueue(label: "com.wovenmatter.pi-durable.sqlite")
  // Touched only on `queue`.
  private var db: OpaquePointer?
  private var statements: [String: OpaquePointer] = [:]
  private var order: [String] = []
  private var registered = false

  /// The prefix of a conversation's tables.
  static func prefix(for conversationID: String) -> String {
    "s" + conversationID.replacingOccurrences(of: "-", with: "").lowercased() + "_"
  }

  /// Opens the store in `directory` for one conversation, which no other connection here has open.
  init(directory: URL, conversationID: String) throws {
    conversation = conversationID.lowercased()
    prefix = Self.prefix(for: conversationID)
    guard Self.open.withLock({ $0.insert(conversation).inserted }) else { throw PiDurableError.inUse }
    registered = true
    do {
      try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
      #if os(iOS)
      try FileManager.default.setAttributes([.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
                                            ofItemAtPath: directory.path)
      #endif
      var handle: OpaquePointer?
      let path = directory.appendingPathComponent(Self.file).path
      guard sqlite3_open_v2(path, &handle, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_NOMUTEX, nil) == SQLITE_OK else {
        let message = handle.map { String(cString: sqlite3_errmsg($0)) } ?? "SQLite could not open the store."
        sqlite3_close_v2(handle)
        throw PiDurableError.failed(message)
      }
      db = handle
      sqlite3_busy_timeout(handle, Self.busyTimeout)
      // As the SDK's Node driver configures it.
      for pragma in ["PRAGMA journal_mode = WAL", "PRAGMA synchronous = NORMAL", "PRAGMA wal_autocheckpoint = 1000"] {
        try execute(pragma)
      }
    } catch {
      close()
      throw error
    }
  }

  // Nothing else holds the connection by now, maybe not even its queue's thread.
  deinit { closeNow() }

  /// Whether the store holds this conversation.
  func exists() throws -> Bool {
    try queue.sync {
      try rows("SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = ?", [prefix + "conversations"]).isEmpty == false
    }
  }

  /// Runs one request from the SDK's database (`{operation, sql, params}` JSON) on the
  /// connection's thread, and returns the reply JavaScript takes (`{ok, value}` JSON).
  func perform(_ json: String) async throws -> String {
    try await withCheckedThrowingContinuation { continuation in
      queue.async { [self] in
        continuation.resume(with: Result {
          let request = try JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any] ?? [:]
          let reply = try JSONSerialization.data(withJSONObject: ["ok": true, "value": try handle(request)], options: [.fragmentsAllowed])
          return String(decoding: reply, as: UTF8.self)
        })
      }
    }
  }

  /// Closes the connection after whatever it is running, folding its log into the store.
  func close() {
    queue.sync { closeNow() }
  }

  private func closeNow() {
    if let db {
      for statement in statements.values { sqlite3_finalize(statement) }
      statements.removeAll()
      order.removeAll()
      sqlite3_exec(db, "PRAGMA wal_checkpoint(TRUNCATE)", nil, nil, nil)
      sqlite3_close_v2(db)
      self.db = nil
    }
    if registered {
      registered = false
      _ = Self.open.withLock { $0.remove(conversation) }
    }
  }

  // MARK: On the queue

  private func handle(_ request: [String: Any]) throws -> Any {
    guard let operation = request["operation"] as? String, let sql = request["sql"] as? String else {
      throw PiDurableError.failed("Invalid SQLite request")
    }
    let params = request["params"] as? [Any] ?? []
    switch operation {
    case "exec":
      guard params.isEmpty else { throw PiDurableError.failed("exec takes no bindings") }
      try execute(sql)
      return NSNull()
    case "run":
      _ = try rows(sql, params, limit: 0)
      return NSNull()
    case "runCounted":
      _ = try rows(sql, params, limit: 0)
      return Int(sqlite3_changes64(db))
    case "get": return try rows(sql, params, limit: 1).first ?? NSNull()
    case "all": return try rows(sql, params)
    default: throw PiDurableError.failed("Unknown SQLite operation")
    }
  }

  private func execute(_ sql: String) throws {
    guard let db else { throw PiDurableError.closed }
    var message: UnsafeMutablePointer<CChar>?
    guard sqlite3_exec(db, sql, nil, nil, &message) == SQLITE_OK else {
      let text = message.map { String(cString: $0) } ?? String(cString: sqlite3_errmsg(db))
      sqlite3_free(message)
      throw PiDurableError.failed(text)
    }
  }

  /// Runs one statement and returns its rows, at most `limit` of them.
  private func rows(_ sql: String, _ params: [Any], limit: Int = .max) throws -> [[String: Any]] {
    guard let db else { throw PiDurableError.closed }
    let statement = try prepared(sql)
    defer {
      sqlite3_reset(statement)
      sqlite3_clear_bindings(statement)
    }
    guard Int(sqlite3_bind_parameter_count(statement)) == params.count else {
      throw PiDurableError.failed("The statement takes \(sqlite3_bind_parameter_count(statement)) bindings, not \(params.count).")
    }
    for (offset, value) in params.enumerated() { try bind(value, at: Int32(offset + 1), in: statement) }
    var found: [[String: Any]] = []
    while true {
      let step = sqlite3_step(statement)
      if step == SQLITE_DONE { break }
      guard step == SQLITE_ROW else { throw PiDurableError.failed(String(cString: sqlite3_errmsg(db))) }
      guard found.count < limit else { continue }
      var row: [String: Any] = [:]
      for column in 0..<sqlite3_column_count(statement) {
        row[String(cString: sqlite3_column_name(statement, column))] = value(statement, column)
      }
      found.append(row)
    }
    return found
  }

  /// A prepared statement, kept for its SQL text: the 256 most recently used.
  private func prepared(_ sql: String) throws -> OpaquePointer {
    if let statement = statements[sql] {
      if let index = order.firstIndex(of: sql) { order.remove(at: index) }
      order.append(sql)
      return statement
    }
    var statement: OpaquePointer?
    guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
      throw PiDurableError.failed(String(cString: sqlite3_errmsg(db)))
    }
    statements[sql] = statement
    order.append(sql)
    if order.count > 256 { sqlite3_finalize(statements.removeValue(forKey: order.removeFirst())) }
    return statement
  }

  private static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

  private func bind(_ value: Any, at index: Int32, in statement: OpaquePointer) throws {
    let result: Int32
    switch value {
    case is NSNull: result = sqlite3_bind_null(statement, index)
    case let text as String: result = sqlite3_bind_text(statement, index, text, Int32(text.utf8.count), Self.transient)
    case let number as NSNumber:
      if CFGetTypeID(number) == CFBooleanGetTypeID() || !CFNumberIsFloatType(number) {
        result = sqlite3_bind_int64(statement, index, number.int64Value)
      } else {
        let double = number.doubleValue
        result = double.rounded() == double && abs(double) < 9.0e15
          ? sqlite3_bind_int64(statement, index, Int64(double)) : sqlite3_bind_double(statement, index, double)
      }
    case let object as [String: Any]:
      if let big = object["bigint"] as? String, let integer = Int64(big) {
        result = sqlite3_bind_int64(statement, index, integer)
      } else if let bytes = object["bytes"] as? [UInt8] {
        result = bytes.withUnsafeBytes { sqlite3_bind_blob(statement, index, $0.baseAddress, Int32($0.count), Self.transient) }
      } else {
        throw PiDurableError.failed("Unsupported SQLite binding")
      }
    default: throw PiDurableError.failed("Unsupported SQLite binding")
    }
    guard result == SQLITE_OK else { throw PiDurableError.failed(String(cString: sqlite3_errmsg(db))) }
  }

  private func value(_ statement: OpaquePointer, _ column: Int32) -> Any {
    switch sqlite3_column_type(statement, column) {
    case SQLITE_INTEGER: return sqlite3_column_int64(statement, column)
    case SQLITE_FLOAT:
      let double = sqlite3_column_double(statement, column)
      return double.isFinite ? double : NSNull()
    case SQLITE_TEXT:
      guard let text = sqlite3_column_text(statement, column) else { return "" }
      return String(decoding: UnsafeRawBufferPointer(start: text, count: Int(sqlite3_column_bytes(statement, column))), as: UTF8.self)
    case SQLITE_BLOB:
      let count = Int(sqlite3_column_bytes(statement, column))
      guard count > 0, let bytes = sqlite3_column_blob(statement, column) else { return ["bytes": [UInt8]()] }
      return ["bytes": Array(UnsafeRawBufferPointer(start: bytes, count: count))]
    default: return NSNull()
    }
  }
}
