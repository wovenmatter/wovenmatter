import Foundation
import WovenLibrary
import WovenProtocol

/// What the device made itself (files saved to Vault or sent from it, the visual replies of
/// its chats) is in its own content store, and no machine can dial the
/// device to fetch it. So the device hands each server it follows that
/// content separately from the rows: for each of its own
/// sessions, what the items after the last one handed to that server name.
/// A file the server does not take waits for the next connection to that
/// server and never holds up the rows. How far each server has been handed,
/// and what waits, is kept in the data folder.
actor ContentHandOff {
  static let largestFile = PutContentPart.maximumSize

  private struct Record: Codable {
    /// Server → session → the last item handed over.
    var handed: [String: [String: Int]] = [:]
    /// Server → last local Vault change checked for a file.
    var vault: [String: Int64]?
    /// Server → files it did not take, tried again on the next connection.
    var waiting: [String: Set<String>] = [:]
    var unavailable: [String: Set<String>]?
  }

  private let library: Library
  private let file: URL
  private var record: Record

  init(library: Library, file: URL) {
    self.library = library
    self.file = file
    record = (try? Data(contentsOf: file)).flatMap { try? JSONDecoder().decode(Record.self, from: $0) } ?? Record()
  }

  /// Hands the server what it lacks. `fresh` on a new connection, when the
  /// files that waited are tried again. Only reading the library can fail.
  func handOver(to client: Client, machineID: String, fresh: Bool = false) async throws {
    if fresh {
      for digest in record.waiting[machineID] ?? [] {
        let sent = await put(digest, to: client)
        try Task.checkCancellation()
        remember(sent, digest: digest, machineID: machineID)
      }
      save()
    }
    let files = try await library.vaultFiles(after: record.vault?[machineID] ?? 0)
    for file in files {
      let sent = await put(file.digest, to: client)
      try Task.checkCancellation()
      remember(sent, digest: file.digest, machineID: machineID)
    }
    if let last = files.last {
      if record.vault == nil { record.vault = [:] }
      record.vault?[machineID] = last.changed
      save()
    }
    for session in try await library.sessions(machineID: library.machineID, includeArchived: true) {
      var after = record.handed[machineID]?[session.id] ?? 0
      while true {
        let items = try await library.items(sessionID: session.id, afterSequence: after)
        guard let last = items.last else { break }
        for item in items {
          for (digest, _) in Self.files(item.content) {
            let sent = await put(digest, to: client)
            try Task.checkCancellation()
            remember(sent, digest: digest, machineID: machineID)
          }
        }
        try Task.checkCancellation()
        after = last.sequence
        record.handed[machineID, default: [:]][session.id] = after
        save()
      }
    }
  }

  /// Once the new owner takes the chat, the normal scan no longer sees it.
  /// Include files a previous pass could not deliver, even across restarts.
  func finish(_ sessionID: String, to client: Client, machineID: String) async throws -> [String] {
    var missing: [String] = []
    var after = 0
    while true {
      let items = try await library.items(sessionID: sessionID, afterSequence: after)
      guard let last = items.last else { return missing }
      for item in items {
        try Task.checkCancellation()
        for (digest, name) in Self.files(item.content) {
          let waiting = record.waiting[machineID]?.contains(digest) == true
          if item.sequence <= (record.handed[machineID]?[sessionID] ?? 0), !waiting,
             !(record.unavailable?[machineID] ?? []).contains(digest) { continue }
          switch await put(digest, to: client) {
          case .failed: throw ProtocolError(.failed, "Could not transfer \(name). Try moving the chat again.")
          case .unavailable: missing.append(name)
          case .sent: break
          }
        }
      }
      after = last.sequence
    }
  }

  /// Forgets a server, once the device no longer follows it.
  func forget(_ machineID: String) {
    let handed = record.handed.removeValue(forKey: machineID)
    let vault = record.vault?.removeValue(forKey: machineID)
    record.unavailable?[machineID] = nil
    let waiting = record.waiting.removeValue(forKey: machineID)
    if handed != nil || waiting != nil || vault != nil { save() }
  }

  private enum Delivery { case sent, failed, unavailable }

  private func remember(_ result: Delivery, digest: String, machineID: String) {
    if result == .failed { record.waiting[machineID, default: []].insert(digest) }
    else { record.waiting[machineID]?.remove(digest) }
    if result == .unavailable {
      if record.unavailable == nil { record.unavailable = [:] }
      record.unavailable?[machineID, default: []].insert(digest)
    } else { record.unavailable?[machineID]?.remove(digest) }
  }

  private func put(_ digest: String, to client: Client) async -> Delivery {
    if (try? await client.call(FetchContent(digest: digest, length: 0), timeout: .seconds(15))) != nil { return .sent }
    let stored: ContentChunk?
    do { stored = try await library.content(digest, length: 0) } catch { return .failed }
    guard let stored, stored.size <= Self.largestFile else { return .unavailable }
    var offset: Int64 = 0
    repeat {
      guard !Task.isCancelled,
            let chunk = try? await library.content(digest, offset: offset, length: PutContentPart.partSize),
            !chunk.data.isEmpty || stored.size == 0 else { return .failed }
      let part = PutContentPart(digest: digest, offset: offset, size: stored.size, data: chunk.data)
      guard (try? await client.call(part, timeout: .seconds(180))) != nil else { return .failed }
      offset += Int64(chunk.data.count)
    } while offset < stored.size
    return .sent
  }

  private static func files(_ content: ItemContent) -> [(String, String)] {
    switch content {
    case .userMessage(_, let attachments, _): attachments.map { ($0.digest, $0.name) }
    case .visualReply(let reply): [(reply.digest, reply.title)]
    default: []
    }
  }

  private func save() {
    try? JSONEncoder().encode(record).write(to: file, options: .atomic)
  }
}
