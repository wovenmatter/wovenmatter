import Foundation
import WovenProtocol

/// Requests about the model servers Pi Durable uses on this machine. Each is
/// checked from here, since its address may only be reachable from here.
func registerLocalModelServers(_ router: inout Router, sessions: SessionManager, secrets: Secrets) {
  /// At most this many servers per machine.
  let limit = 12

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
    let saved = try await secrets.localModelServers()
    let existing = try replacement(in: saved)
    let entered = request.key.trimmingCharacters(in: .whitespacesAndNewlines)
    let key = entered.isEmpty ? existing.map { saved[$0].key } ?? "" : entered
    let url = existing.map { saved[$0].server.url } ?? request.url
    let probed = try await pi.control(.object(["action": .string("probe-local-server"), "url": .string(url), "key": .string(key)]),
                                      events: { _ in }, answers: nil)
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
      let server = LocalModelServer(id: previous?.server.id ?? "local-server-" + UUID().uuidString.lowercased(),
                                    url: checked, models: models, verifiedAt: Date(),
                                    reportedContextWindows: reported.isEmpty ? nil : reported,
                                    contextWindows: previous?.server.contextWindows,
                                    reportedMaxOutputTokens: outputs.isEmpty ? nil : outputs,
                                    maxOutputTokens: previous?.server.maxOutputTokens,
                                    reportedNames: names.isEmpty ? nil : names,
                                    reportedReasoning: reasoning.isEmpty ? nil : reasoning)
      let entry = Secrets.SavedModelServer(server: server, key: entered.isEmpty ? previous?.key ?? key : key)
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

/// The token limits a server check reported for `models`, each a count of
/// tokens a person could also set.
func reportedLimits(_ value: JSONValue?, models: [String]) -> [String: Int] {
  guard case .object(let fields)? = value else { return [:] }
  var limits: [String: Int] = [:]
  for model in models {
    guard let tokens = fields[model]?.int, LocalModelServer.Limit.range.contains(tokens) else { continue }
    limits[model] = tokens
  }
  return limits
}

/// The display names a server check reported for `models`: one line of at most 256
/// characters each, and none that only repeats the id.
func reportedNames(_ value: JSONValue?, models: [String]) -> [String: String] {
  guard case .object(let fields)? = value else { return [:] }
  var names: [String: String] = [:]
  for model in models {
    guard let name = fields[model]?.string?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty, name != model,
          name.count <= 256, !name.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else { continue }
    names[model] = name
  }
  return names
}

/// The reasoning a server check reported for `models`: each model's efforts,
/// at most 16 names of up to 32 letters, digits, `-` or `_`, with a default
/// that is one of them.
func reportedReasoning(_ value: JSONValue?, models: [String]) -> [String: LocalModelReasoning] {
  guard case .object(let fields)? = value else { return [:] }
  var reasoning: [String: LocalModelReasoning] = [:]
  for model in models {
    guard let entry = fields[model] else { continue }
    var efforts: [String] = []
    for case .string(let effort) in entry["efforts"]?.array ?? [] where !efforts.contains(effort) && efforts.count < 16
      && (1...32).contains(effort.count) && effort.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") }) {
      efforts.append(effort)
    }
    guard !efforts.isEmpty else { continue }
    func flag(_ key: String) -> Bool? { if case .bool(let value)? = entry[key] { value } else { nil } }
    reasoning[model] = LocalModelReasoning(efforts: efforts, defaultEffort: entry["defaultEffort"]?.string.flatMap { efforts.contains($0) ? $0 : nil },
                                           defaultEnabled: flag("defaultEnabled"), mandatory: flag("mandatory"))
  }
  return reasoning
}
