import Foundation
import WovenProtocol

/// Requests about the model servers Pi Durable uses on this machine. Each is
/// checked from here, since its address may only be reachable from here.
func registerLocalModelServers(_ router: inout Router, sessions: SessionManager, secrets: Secrets) {
  let limit = LocalModelServer.maximumServers

  router.on(ListLocalModelServers.self) { _, _ in
    try await secrets.localModelServers().map(\.server)
  }
  router.on(ConnectLocalModelServer.self) { request, _ in
    guard let pi = await sessions.runtime(.piDurable) as? PiDurableRuntime else {
      throw ProtocolError(.badRequest, "This machine has no Pi Durable runtime.")
    }
    // Check before probing, then again when committing against the latest saved list.
    @Sendable func replacement(in saved: [Secrets.SavedModelServer]) throws -> Int? {
      if let id = request.replacing {
        guard let index = saved.firstIndex(where: { $0.server.id == id }) else {
          throw ProtocolError(.notFound, "That model server is no longer connected.")
        }
        return index
      }
      guard saved.count < limit else { throw ProtocolError(.badRequest, "You can connect up to \(limit) local model servers.") }
      return nil
    }
    let savedBefore = try await secrets.localModelServers()
    let existing = try replacement(in: savedBefore)
    let entered = request.key.trimmingCharacters(in: .whitespacesAndNewlines)
    let key = entered.isEmpty ? existing.map { savedBefore[$0].key } ?? "" : entered
    let url: String
    if let existing { url = savedBefore[existing].server.url }
    else { url = await modelServerAddress(request.url.trimmingCharacters(in: .whitespacesAndNewlines)) }
    let probed = try await pi.control(.object(["action": .string("probe-local-server"), "url": .string(url), "key": .string(key)]))
    guard let checked = probed["url"]?.string, let models = probed["models"]?.array?.compactMap(\.string) else {
      throw ProtocolError(.failed, "Pi Durable could not check the server.")
    }
    let reported = reportedLimits(probed["contextWindows"], models: models)
    let outputs = reportedLimits(probed["maxOutputTokens"], models: models)
    let names = reportedNames(probed["names"], models: models)
    let reasoning = reportedReasoning(probed["reasoning"], models: models)
    let server = try await secrets.updateLocalModelServers { saved in
      let index = try replacement(in: saved)
      let previous = index.map { saved[$0] }
      guard previous?.key == existing.map({ savedBefore[$0].key }) else {
        throw ProtocolError(.badRequest, "The server key changed during the check. Check again.")
      }
      let server = LocalModelServer(id: previous?.server.id ?? "local-server-" + UUID().uuidString.lowercased(),
                                    url: checked, models: models, verifiedAt: Date(),
                                    reportedContextWindows: reported.isEmpty ? nil : reported,
                                    contextWindows: previous?.server.contextWindows,
                                    reportedMaxOutputTokens: outputs.isEmpty ? nil : outputs,
                                    maxOutputTokens: previous?.server.maxOutputTokens,
                                    reportedNames: names.isEmpty ? nil : names,
                                    reportedReasoning: reasoning.isEmpty ? nil : reasoning)
      let entry = Secrets.SavedModelServer(server: server, key: key)
      if let index { saved[index] = entry } else { saved.append(entry) }
      return server
    }
    await sessions.readAgain(.piDurable, checkLocalServers: false)
    return server
  }
  router.on(SetLocalModelLimit.self) { request, _ in
    let server = try await secrets.updateLocalModelServers { saved in
      guard let index = saved.firstIndex(where: { $0.server.id == request.id }) else {
        throw ProtocolError(.notFound, "That model server is no longer connected.")
      }
      guard saved[index].server.models.contains(request.model) else {
        throw ProtocolError(.notFound, "That server no longer lists \(request.model). Connect it again to check its models.")
      }
      if let tokens = request.tokens, !LocalModelServer.Limit.range.contains(tokens) {
        throw ProtocolError(.badRequest, "Enter a whole number of tokens above zero within the supported range.")
      }
      let field = request.limit == .contextWindow ? \LocalModelServer.contextWindows : \LocalModelServer.maxOutputTokens
      var overrides = saved[index].server[keyPath: field] ?? [:]
      overrides[request.model] = request.tokens
      saved[index].server[keyPath: field] = overrides.isEmpty ? nil : overrides
      return saved[index].server
    }
    await sessions.readAgain(.piDurable, checkLocalServers: false)
    return server
  }
  router.on(RemoveLocalModelServer.self) { request, _ in
    try await secrets.updateLocalModelServers { saved in saved.removeAll { $0.server.id == request.id } }
    await sessions.readAgain(.piDurable, checkLocalServers: false)
    return Done()
  }
}
