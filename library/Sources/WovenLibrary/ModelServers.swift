import Foundation
import WovenProtocol
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

/// A server together with its credential. Only the server part goes to a UI.
public struct SavedModelServer: Codable, Sendable, Equatable {
  public var server: LocalModelServer
  public var key: String

  public init(server: LocalModelServer, key: String) {
    self.server = server
    self.key = key
  }
}

/// Tailnet model servers in the library. A key replacement gets a fresh id so
/// a late copy of the previous key can never displace the replacement.
public struct SharedModelServers: Sendable {
  private let library: Library
  private let privateKey: Curve25519.KeyAgreement.PrivateKey

  public static func open(library: Library, privateKey: Curve25519.KeyAgreement.PrivateKey) async throws -> SharedModelServers {
    let published = SQLValue.text(privateKey.publicKey.rawRepresentation.base64EncodedString())
    if try await library.row("machines", id: library.machineID)?.values["public_key"] != published {
      try await library.put("machines", id: library.machineID, ["public_key": published])
    }
    return SharedModelServers(library: library, privateKey: privateKey)
  }

  /// A device that has replaced its private key needs a fresh copy too.
  private var recipient: String { library.machineID + ":" + privateKey.publicKey.rawRepresentation.base64EncodedString() }

  private struct Overrides: Codable, Equatable {
    let contextWindows: [String: Int]?
    let maxOutputTokens: [String: Int]?

    init(_ server: LocalModelServer) {
      contextWindows = server.contextWindows
      maxOutputTokens = server.maxOutputTokens
    }
  }

  public func list() async throws -> [SavedModelServer] {
    try await library.read { try entries($0) }
  }

  /// Include a server only once this device can open the key for its exact
  /// address. Sync can deliver the rows in any order, across several pages.
  private func entries(_ db: Connection) throws -> [SavedModelServer] {
    let rows = try db.query("""
      SELECT s.id, s.url, s.key_id, k.sealed, c.catalog, l.overrides
      FROM model_servers s
      JOIN model_server_keys k ON k.id = s.key_id || ':' || ? AND k.deleted = 0
      JOIN model_catalogs c ON c.id = s.id AND c.deleted = 0
      LEFT JOIN model_limits l ON l.id = s.id AND l.deleted = 0
      WHERE s.deleted = 0 ORDER BY s.id
      """, [.text(recipient)])
    return rows.compactMap { row in
      guard case .blob(let catalog) = row["catalog"],
            var server = try? JSONDecoder().decode(LocalModelServer.self, from: catalog),
            server.id == row.text("id"), server.url == row.text("url"), server.isShared,
            let key = open(row) else { return nil }
      if case .blob(let data) = row["overrides"], let overrides = try? JSONDecoder().decode(Overrides.self, from: data) {
        server.contextWindows = overrides.contextWindows
        server.maxOutputTokens = overrides.maxOutputTokens
      }
      return SavedModelServer(server: server, key: key)
    }
  }

  /// Publish servers from private storage before retiring their local copies.
  /// An interrupted save, even followed by a remote edit or deletion, is safe to retry.
  public func publish(_ saved: [SavedModelServer]) async throws {
    guard !saved.isEmpty else { return }
    try await library.write { writer in
      for entry in saved where try writer.row("model_servers", entry.server.id) == nil {
        try save(entry, replacing: nil, writer)
      }
    }
  }

  /// Read, edit and write on the library's one write lane. A slow probe
  /// therefore sees changes that arrived while it was out on the network.
  public func update<T: Sendable>(_ change: @escaping @Sendable (inout [SavedModelServer]) throws -> T) async throws -> T {
    try await library.write { writer in
      let before = try entries(writer.db)
      var after = before
      let result = try change(&after)
      for entry in before where !after.contains(where: { $0.server.id == entry.server.id }) {
        try writer.delete("model_servers", id: entry.server.id)
      }
      for entry in after {
        let previous = before.first { $0.server.id == entry.server.id }
        if entry != previous { try save(entry, replacing: previous, writer) }
      }
      return result
    }
  }

  private func save(_ entry: SavedModelServer, replacing previous: SavedModelServer?, _ writer: Writer) throws {
    var server = entry.server
    let id = server.id
    guard server.isShared, id.hasPrefix("local-server-"), UUID(uuidString: String(id.dropFirst("local-server-".count))) != nil,
          !entry.key.isEmpty, previous == nil || previous?.server.url == server.url else {
      throw LibraryError(.invalid, "Invalid shared model server.")
    }
    if previous?.key != entry.key {
      // Only retire the key we replaced. A partial sync might have brought
      // copies of another key before the row selecting it.
      if let old = try writer.row("model_servers", id)?.text("key_id") {
        let copies = try writer.db.query("SELECT id FROM model_server_keys WHERE server_id = ? AND deleted = 0", [.text(id)])
        for copy in copies {
          if let name = copy.text("id"), name.hasPrefix(old + ":") { try writer.delete("model_server_keys", id: name) }
        }
      }
      let keyID = UUID().uuidString.lowercased()
      try writer.put("model_servers", id: id, ["url": .text(server.url), "key_id": .text(keyID)])
      for machine in try writer.db.query("SELECT id AS recipient, public_key FROM machines WHERE deleted = 0 AND public_key IS NOT NULL") {
        try seal(entry.key, server: id, url: server.url, keyID: keyID, for: machine, writer)
      }
      guard try writer.row("model_server_keys", "\(keyID):\(recipient)") != nil else {
        throw LibraryError(.invalid, "Could not save this device’s copy of the model server key.")
      }
    }
    // A catalog refresh and an override made offline must both survive sync.
    let limits = Overrides(server)
    if previous.map({ Overrides($0.server) }) != limits {
      try writer.put("model_limits", id: id, ["server_id": .text(id), "overrides": .blob(try JSONEncoder().encode(limits))])
    }
    var old = previous?.server
    old?.contextWindows = nil
    old?.maxOutputTokens = nil
    server.contextWindows = nil
    server.maxOutputTokens = nil
    if server != old {
      try writer.put("model_catalogs", id: id, ["server_id": .text(id), "catalog": .blob(try JSONEncoder().encode(server))])
    }
  }

  private func open(_ row: Row) -> String? {
    guard let id = row.text("id"), let url = row.text("url"), let keyID = row.text("key_id"),
          case .blob(let sealed) = row["sealed"],
          let data = try? Sealing.open(sealed, name: "\(id):\(keyID):\(url)", with: privateKey) else { return nil }
    return String(data: data, encoding: .utf8)
  }

  private func seal(_ key: String, server: String, url: String, keyID: String, for machine: Row, _ writer: Writer) throws {
    guard let recipient = machine.text("recipient"), let text = machine.text("public_key"), let raw = Data(base64Encoded: text),
          let publicKey = try? Curve25519.KeyAgreement.PublicKey(rawRepresentation: raw) else { return }
    let sealed = try Sealing.seal(Data(key.utf8), name: "\(server):\(keyID):\(url)", for: publicKey)
    try writer.put("model_server_keys", id: "\(keyID):\(recipient):\(text)",
                   ["server_id": .text(server), "machine_id": .text(recipient), "sealed": .blob(sealed)])
  }

  /// A new device can join after a server is saved. Only fill missing copies
  /// of the current key, from a device that can already open it.
  private func shareKeys() async throws {
    try await library.write { writer in
      let missing = try writer.db.query("""
        SELECT s.id, s.url, s.key_id, k.sealed, m.id AS recipient, m.public_key
        FROM model_servers s
        JOIN model_server_keys k ON k.id = s.key_id || ':' || ? AND k.deleted = 0
        CROSS JOIN machines m
        WHERE s.deleted = 0 AND m.deleted = 0 AND m.public_key IS NOT NULL
          AND NOT EXISTS (SELECT 1 FROM model_server_keys WHERE id = s.key_id || ':' || m.id || ':' || m.public_key)
        """, [.text(recipient)])
      for row in missing {
        guard let id = row.text("id"), let url = row.text("url"), let keyID = row.text("key_id"),
              let key = open(row) else { continue }
        try seal(key, server: id, url: url, keyID: keyID, for: row, writer)
      }
    }
  }
}

extension SharedModelServers {
  /// Follow the library until it closes. A machine may join before or after
  /// our own copy arrives. Retry distribution in either case.
  public func watch(changed: @escaping @Sendable () -> Void = {}) {
    let changes = library.changes()
    let start = library.changed
    Task {
      var last = start
      try? await shareKeys()
      for await counter in changes {
        let after = last
        let updates = try? await library.read { db in
          let models = try !db.query("\(Library.modelChanges) LIMIT 1", [.integer(after), .text(library.machineID)]).isEmpty
          let machines = try !db.query("SELECT 1 FROM machines WHERE changed > ? LIMIT 1", [.integer(after)]).isEmpty
          return (models, machines)
        }
        guard let (models, machines) = updates else { continue }
        if models { changed() }
        if models || machines { try? await shareKeys() }
        last = counter
      }
    }
  }
}
