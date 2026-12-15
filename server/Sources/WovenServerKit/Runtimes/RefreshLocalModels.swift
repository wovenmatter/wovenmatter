import Foundation
import WovenProtocol

extension PiDurableRuntime {
  /// Repeat only the catalog GET. A saved server may predate reported reasoning,
  /// or may have changed the models it serves since the last connection check.
  package func refreshLocalModels() async throws {
    guard let secrets = credentials.current else { return }
    let saved = try await secrets.localModelServers()
    guard !saved.isEmpty else { return }
    let servers = saved.map { JSONValue.object(["url": .string($0.server.url), "key": .string($0.key)]) }
    let result = try await control(.object(["action": .string("local-catalogs"), "servers": .array(servers)]),
                                   events: { _ in }, answers: nil)
    guard let catalogs = result.array, catalogs.count == saved.count else {
      throw RuntimeError.failed("Pi Durable could not read the local model catalogs.")
    }
    try await secrets.applyLocalCatalogs(catalogs, for: saved)
  }
}

extension Secrets {
  /// Read and write on the secrets actor without suspension. Never resurrect a
  /// removed server or overwrite edits made while the network request was running.
  func applyLocalCatalogs(_ catalogs: [JSONValue], for original: [SavedModelServer]) throws {
    let failed = try updateLocalModelServers { saved in
      var failed = false
      for (before, result) in zip(original, catalogs) {
        guard let index = saved.firstIndex(where: { $0.server.id == before.server.id }),
              saved[index].key == before.key, saved[index].server.url == before.server.url,
              saved[index].server.verifiedAt == before.server.verifiedAt else { continue }
        guard result["url"]?.string == before.server.url, let models = result["models"]?.array?.compactMap(\.string),
              !models.isEmpty else { failed = true; continue }
        var server = saved[index].server
        let windows = reportedLimits(result["contextWindows"], models: models)
        let outputs = reportedLimits(result["maxOutputTokens"], models: models)
        let names = reportedNames(result["names"], models: models)
        let reasoning = reportedReasoning(result["reasoning"], models: models)
        server.models = models
        server.reportedContextWindows = windows.isEmpty ? nil : windows
        server.reportedMaxOutputTokens = outputs.isEmpty ? nil : outputs
        server.reportedNames = names.isEmpty ? nil : names
        server.reportedReasoning = reasoning.isEmpty ? nil : reasoning
        saved[index].server = server
      }
      return failed
    }
    if failed { throw RuntimeError.failed("Some local model servers could not be reached. Their last catalogs are still in use.") }
  }
}
