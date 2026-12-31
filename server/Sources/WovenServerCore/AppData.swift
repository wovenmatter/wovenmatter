import Foundation
import WovenLibrary
import WovenProtocol

/// Runs the scripts apps are linked to. A machine has one; a device, which
/// runs no scripts, has none.
package protocol AppDataScripts: Sendable {
  /// `path` as an app may be linked to it, or a `ToolFailure` saying what is wrong with it.
  func checked(_ path: String) throws -> String
  /// Gives `script` the request and returns what it wrote. A failure is a
  /// `ProtocolError` that says why in words for the person.
  func run(_ script: String, request: Data) async throws -> Data
}

/// Apps' requests to the scripts they are linked to (`AppDataLink`): carried
/// out here when this machine holds the data, else sent to the machine that
/// does. The last answers another machine gave the apps opened here are kept
/// beside the library, unsynced, so an app still opens with its data while
/// that machine is away.
package final class AppData: Sendable {
  /// The largest answer: JSON inside a message takes at most twice its size.
  package static let maximumAnswer = 30 << 20
  /// How long a script may take, which its machine enforces.
  package static let scriptLimit = Duration.seconds(60)

  private let library: Library
  private let peers: (any Peers)?
  package let scripts: (any AppDataScripts)?
  private let kept: KeptAnswers

  package init(library: Library, peers: (any Peers)?, scripts: (any AppDataScripts)?) {
    self.library = library
    self.peers = peers
    self.scripts = scripts
    kept = KeptAnswers(folder: library.folder.appendingPathComponent(Library.appDataFolder, isDirectory: true))
  }

  /// Forgets the answers of apps that were deleted.
  package func prune() async {
    guard let artifacts = try? await library.artifacts(includeTrashed: true) else { return }
    await kept.keepOnly(Set(artifacts.map(\.id)))
  }

  /// `forwarded`: it came from another machine, so it is answered here or not at all.
  package func answer(_ request: AskAppData, forwarded: Bool) async throws -> AppDataAnswer {
    let body = NoteDocument.decode(try await library.artifact(request.artifactID).body)
    guard let link = body.dataLink else { throw ProtocolError(.notFound, "This app isn't linked to any data.") }
    guard link == request.link else { throw ProtocolError(.conflict, "This app now uses other data. Open it again.") }
    guard (try? JSONSerialization.jsonObject(with: Data(request.request.utf8))) is [String: Any] else {
      throw ProtocolError(.badRequest, "A request to an app's data must be a JSON object.")
    }
    if link.machineID == library.machineID { return try await run(link.script, request) }
    guard !forwarded else {
      throw ProtocolError(.notOwner, "This app's data is on another machine.", machineID: link.machineID)
    }
    return try await fetch(link, request)
  }

  private func run(_ script: String, _ request: AskAppData) async throws -> AppDataAnswer {
    guard let scripts else { throw ProtocolError(.refused, "An iPhone or iPad holds no data for apps.") }
    var data = try await scripts.run(script, request: Data(request.request.utf8))
    if data.allSatisfy({ [9, 10, 13, 32].contains($0) }) { data = Data("null".utf8) }
    let digest = Library.digest(of: data)
    if digest == request.known { return AppDataAnswer(answer: nil, digest: digest, at: Date()) }
    guard (try? JSONSerialization.jsonObject(with: data, options: .fragmentsAllowed)) != nil,
          let text = String(data: data, encoding: .utf8) else {
      throw ProtocolError(.failed, "The app's data script didn't write JSON. It began: \(String(decoding: data.prefix(200), as: UTF8.self))")
    }
    return AppDataAnswer(answer: text, digest: digest, at: Date())
  }

  private func fetch(_ link: AppDataLink, _ request: AskAppData) async throws -> AppDataAnswer {
    let key = KeptAnswers.Key(artifactID: request.artifactID, link: link, request: request.request)
    let last = request.watching ? await kept.read(key) : nil
    // An app that has just opened draws what it last showed, then asks for what is there now.
    if request.known == nil, let last { return AppDataAnswer(answer: last.answer, digest: last.digest, at: last.at, kept: .opening) }
    let name = (try? await library.machine(link.machineID))?.name ?? "The machine with this app's data"
    let failure: ProtocolError
    var sent = request
    // An answer without its text can only confirm the one that is kept.
    if request.watching, last?.digest != request.known { sent.known = nil }
    if let client = await peers?.client(for: link.machineID) {
      do {
        var reply = try await client.call(sent, timeout: Self.scriptLimit + .seconds(15))
        reply.at = Date()
        if request.watching { await kept.write(reply, for: key) }
        return reply
      } catch let error as ProtocolError {
        throw error.code == .unknownMethod
          ? ProtocolError(.failed, "Update Woven Matter on \(name) to use this app's data.") : error
      } catch {
        // It was sent, so the script may have carried it out.
        failure = ProtocolError(.ownerUnreachable, "\(name) didn't answer. It may still have done this; check before trying again.")
      }
    } else {
      failure = ProtocolError(.ownerUnreachable, request.watching
        ? "\(name) is offline, and this hasn't been shown on this device before." : "\(name) is offline, so this can't be done until it is back.")
    }
    guard let last else { throw failure }
    return AppDataAnswer(answer: last.digest == request.known ? nil : last.answer, digest: last.digest, at: last.at, kept: .unreachable)
  }
}

/// The last answers apps showed here, a file each. The file's modification
/// date is when the answer was last known to be current.
private actor KeptAnswers {
  struct Key {
    let artifactID: String
    /// Another script or machine is other data.
    let name: String
    init(artifactID: String, link: AppDataLink, request: String) {
      self.artifactID = artifactID
      name = Library.digest(of: Data("\(link.machineID)\n\(link.script)\n\(request)".utf8))
    }
  }

  /// The most kept for one app; the answers used longest ago go first.
  private static let most = (count: 100, bytes: 64 << 20)
  private let folder: URL
  init(folder: URL) { self.folder = folder }

  private func folder(of artifactID: String) -> URL {
    folder.appendingPathComponent(Library.digest(of: Data(artifactID.utf8)), isDirectory: true)
  }

  private func file(_ key: Key) -> URL { folder(of: key.artifactID).appendingPathComponent(key.name) }

  func read(_ key: Key) -> (answer: String, digest: String, at: Date)? {
    let file = file(key)
    guard let data = try? Data(contentsOf: file), let answer = String(data: data, encoding: .utf8),
          let at = (try? FileManager.default.attributesOfItem(atPath: file.path))?[.modificationDate] as? Date else { return nil }
    return (answer, Library.digest(of: data), at)
  }

  /// Keeps a new answer, or notes that the kept one is still current if it is the one meant.
  func write(_ reply: AppDataAnswer, for key: Key) {
    let file = file(key), manager = FileManager.default
    guard let answer = reply.answer else {
      guard read(key)?.digest == reply.digest else { return }
      try? manager.setAttributes([.modificationDate: reply.at], ofItemAtPath: file.path)
      return
    }
    try? manager.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
    guard (try? Data(answer.utf8).write(to: file, options: .atomic)) != nil else { return }
    let keys: Set<URLResourceKey> = [.contentModificationDateKey, .fileSizeKey]
    let files = ((try? manager.contentsOfDirectory(at: file.deletingLastPathComponent(), includingPropertiesForKeys: Array(keys))) ?? [])
      .compactMap { url in (try? url.resourceValues(forKeys: keys)).map { (url, $0.contentModificationDate ?? .distantPast, $0.fileSize ?? 0) } }
      .sorted { $0.1 > $1.1 }
    var bytes = 0
    for (index, entry) in files.enumerated() {
      bytes += entry.2
      if index >= Self.most.count || (index > 0 && bytes > Self.most.bytes) { try? manager.removeItem(at: entry.0) }
    }
  }

  func keepOnly(_ artifactIDs: Set<String>) {
    let names = Set(artifactIDs.map { Library.digest(of: Data($0.utf8)) })
    for url in (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
    where !names.contains(url.lastPathComponent) {
      try? FileManager.default.removeItem(at: url)
    }
  }
}

package func registerAppData(_ router: inout Router, appData: AppData) {
  router.on(AskAppData.self) { request, caller in
    try await appData.answer(request, forwarded: caller.hello.role != .ui)
  }
}
