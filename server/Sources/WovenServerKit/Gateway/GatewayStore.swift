import Foundation
import WovenLibrary
import WovenProtocol

/// The gateway's servers, in the synced setting `mcpGateway`
/// (`{"enabled": Bool, "servers": [GatewayServer]}`, secret values blank),
/// and what is kept sealed for each: its secret values and client secret
/// (`mcp-gateway.values.<name>`) and Woven Matter's sign-in to it
/// (`mcp-gateway.token.<name>`). The two are apart because any machine
/// refreshes a sign-in while the person edits the values. The setting also
/// names each server's current sign-in (`signIns`), which a refresh never
/// writes: a sign-out or new sign-in on one machine outlasts a refresh
/// another machine finishes later.
actor GatewayStore {
  static let settingKey = gatewaySetting
  static let secretPrefix = "mcp-gateway."

  let library: Library
  let secrets: Secrets
  /// Every write, held across its awaits, so two never interleave.
  private let writing = AsyncLock()

  init(library: Library, secrets: Secrets) {
    self.library = library
    self.secrets = secrets
  }

  /// A server's secret values, kept only for the destination they were
  /// entered for (`origin`): a server pointed elsewhere needs them again.
  struct Saved: Codable, Sendable {
    var values: [String: String] = [:]
    var clientSecret: String?
    var origin: String?
  }

  /// Where a server's secrets go, as this machine reaches it: a URL's
  /// scheme, host and port, or the program with its arguments. `${NAME}`
  /// references are filled in from this machine's environment, so a machine
  /// that would reach somewhere else doesn't get the secrets.
  static func origin(of transport: GatewayTransport) -> String {
    switch transport {
    case .http(let url, _):
      let trimmed = url.trimmingCharacters(in: .whitespaces)
      guard let components = URLComponents(string: (try? expanded(trimmed)) ?? trimmed) else { return "url:" + url }
      return "url:\(components.scheme?.lowercased() ?? "")://\(components.host?.lowercased() ?? "")\(components.port.map { ":\($0)" } ?? "")"
    case .command(let command, let arguments, _):
      let trimmed = command.trimmingCharacters(in: .whitespaces)
      return (["command:" + ((try? expanded(trimmed)) ?? trimmed)] + arguments).joined(separator: "\n")
    }
  }

  // MARK: The setting

  /// Whether sessions get the servers, and the servers as saved, with
  /// whether each secret is saved.
  func config() async -> (isEnabled: Bool, servers: [GatewayServer]) {
    let value = (try? await library.setting(Self.settingKey))?.value
    var servers = value?["servers"]?.array?.compactMap { try? $0.decode(GatewayServer.self) }
      .filter { GatewayServer.isValidName($0.name) } ?? []
    for index in servers.indices {
      let saved = await saved(servers[index].name, for: servers[index].transport)
      servers[index] = Self.marked(servers[index], saved: saved)
    }
    return (value?["enabled"]?.bool == true, servers)
  }

  func server(_ name: String) async -> GatewayServer? {
    await config().servers.first { $0.name == name }
  }

  func setEnabled(_ isEnabled: Bool) async throws {
    try await writing.run { try await self.write(isEnabled: isEnabled, servers: self.config().servers) }
  }

  func save(_ request: SaveGatewayServer) async throws {
    try await writing.run { try await self.saveNow(request) }
  }

  /// Only update the exact destination and slot the local user approved.
  func applySecret(to server: GatewayServer, origin: String, field: String?, value: String) async throws {
    try await writing.run {
      guard await self.server(server.name) == server, Self.origin(of: server.transport) == origin else {
        throw ToolFailure("The gateway destination changed. Request a new secret.")
      }
      let request = SaveGatewayServer(server: server, replacing: server.name,
                                      secrets: field.map { [$0: value] } ?? [:], clientSecret: field == nil ? value : nil)
      try await self.saveNow(request)
    }
  }

  private func saveNow(_ request: SaveGatewayServer) async throws {
    var server = request.server
    server.name = server.name.trimmingCharacters(in: .whitespaces)
    guard GatewayServer.isValidName(server.name) else {
      throw ProtocolError(.badRequest, "A server's name starts with a lowercase letter and uses only lowercase letters, digits, - and _, up to 48 characters. woven is taken.")
    }
    switch server.transport {
    case .http(let url, _):
      guard gatewayCredentialDestination((try? Self.expanded(url)) ?? url) != nil || url.contains("${") else {
        throw ProtocolError(.badRequest, "A server's address is https, or http on this machine.")
      }
    case .command(let command, _, let environment):
      let command = command.trimmingCharacters(in: .whitespaces)
      guard !command.isEmpty else { throw ProtocolError(.badRequest, "Give the command that starts the server.") }
      // A path inside the chat's folder is a different program in each folder.
      let program = (try? Self.expanded(command)) ?? command
      if program.contains("/"), !program.hasPrefix("/"), environment.contains(where: \.isSecret) {
        throw ProtocolError(.badRequest, "A command with secret values is a full path or a program on the PATH.")
      }
    }
    let current = await config()
    var servers = current.servers
    let previous = request.replacing.flatMap { name in servers.first { $0.name == name } }
    if server.name != request.replacing, servers.contains(where: { $0.name == server.name }) {
      throw ProtocolError(.badRequest, "There is already a server named \(server.name).")
    }
    // Secret values: what was entered, else what was saved under the old
    // name, while the server still goes to the same place.
    let origin = Self.origin(of: server.transport)
    let old = await saved(request.replacing ?? server.name, origin: origin)
    var saved = Saved(origin: origin)
    for value in server.transport.values where value.isSecret {
      if let entered = request.secrets[value.name], !entered.isEmpty {
        saved.values[value.name] = entered
      } else if let kept = old.values[value.name] {
        saved.values[value.name] = kept
      }
    }
    if server.clientID?.isEmpty == false {
      saved.clientSecret = request.clientSecret.map { $0.isEmpty ? nil : $0 } ?? old.clientSecret
      if server.issuer?.trimmingCharacters(in: .whitespaces).isEmpty != false { server.issuer = nil }
    } else {
      server.clientID = nil
      server.issuer = nil
    }
    server = Self.stored(server)
    servers.removeAll { $0.name == request.replacing || $0.name == server.name }
    servers.append(server)
    servers.sort { $0.name < $1.name }
    try await setSaved(server.name, saved)
    var signIns = await signIns()
    if let previous, previous.name != server.name {
      try await setSaved(previous.name, nil)
      try await setToken(previous.name, nil)
      signIns[previous.name] = nil
    }
    // A sign-in serves the address and client it was given for.
    if let previous, Self.signInChanged(previous, server) || previous.name != server.name {
      try await setToken(server.name, nil)
      signIns[server.name] = nil
    }
    try await write(isEnabled: current.isEnabled, servers: servers, signIns: signIns)
  }

  func remove(_ name: String) async throws {
    try await writing.run {
      let current = await self.config()
      try await self.write(isEnabled: current.isEnabled, servers: current.servers.filter { $0.name != name })
      try await self.setSaved(name, nil)
      try await self.setToken(name, nil)
    }
  }

  /// Writes the setting; a sign-in is kept only for a server still in it.
  /// Each write is new (`written`), even one that changed only a secret, so
  /// every machine's channels ask for their tools again.
  private func write(isEnabled: Bool, servers: [GatewayServer], signIns: [String: String]? = nil) async throws {
    let encoded = try servers.map { try JSONValue(encoding: Self.stored($0)) }
    var kept: [String: String]
    if let signIns { kept = signIns } else { kept = await self.signIns() }
    let names = Set(servers.map(\.name))
    kept = kept.filter { names.contains($0.key) }
    _ = try await library.setSetting(Self.settingKey, to: .object([
      "enabled": .bool(isEnabled), "servers": .array(encoded), "signIns": .object(kept.mapValues { .string($0) }),
      "written": .string(UUID().uuidString),
    ]))
  }

  /// Each server's current sign-in, by name.
  private func signIns() async -> [String: String] {
    let value = (try? await library.setting(Self.settingKey))?.value
    return (value?["signIns"]?.objectValue ?? [:]).compactMapValues(\.string)
  }

  /// A server as the setting keeps it: secret values blank, nothing derived.
  private static func stored(_ server: GatewayServer) -> GatewayServer {
    var server = server
    func clean(_ values: [GatewayValue]) -> [GatewayValue] {
      values.filter { !$0.name.isEmpty }.map { GatewayValue(name: $0.name, value: $0.isSecret ? "" : $0.value, isSecret: $0.isSecret) }
    }
    switch server.transport {
    case .http(let url, let headers): server.transport = .http(url: url.trimmingCharacters(in: .whitespaces), headers: clean(headers))
    case .command(let command, let arguments, let environment):
      server.transport = .command(command: command.trimmingCharacters(in: .whitespaces), arguments: arguments, environment: clean(environment))
    }
    server.hasClientSecret = false
    return server
  }

  private static func marked(_ server: GatewayServer, saved: Saved) -> GatewayServer {
    var server = server
    func mark(_ values: [GatewayValue]) -> [GatewayValue] {
      values.map { var value = $0; value.isSaved = value.isSecret && saved.values[value.name] != nil; return value }
    }
    switch server.transport {
    case .http(let url, let headers): server.transport = .http(url: url, headers: mark(headers))
    case .command(let command, let arguments, let environment):
      server.transport = .command(command: command, arguments: arguments, environment: mark(environment))
    }
    server.hasClientSecret = saved.clientSecret != nil
    return server
  }

  private static func signInChanged(_ old: GatewayServer, _ new: GatewayServer) -> Bool {
    guard case .http(let oldURL, _) = old.transport, case .http(let newURL, _) = new.transport else { return true }
    return oldURL != newURL || old.clientID != new.clientID || old.issuer != new.issuer
  }

  // MARK: Sealed

  /// What is saved for a server, only while it goes where it was entered for.
  func saved(_ name: String, for transport: GatewayTransport) async -> Saved {
    await saved(name, origin: Self.origin(of: transport))
  }

  private func saved(_ name: String, origin: String) async -> Saved {
    guard let data = try? await secrets.secret(Self.secretPrefix + "values." + name), !data.isEmpty,
          let saved = try? JSONDecoder().decode(Saved.self, from: data), saved.origin == origin else { return Saved() }
    return saved
  }

  private func setSaved(_ name: String, _ saved: Saved?) async throws {
    let empty = saved.map { $0.values.isEmpty && $0.clientSecret == nil } ?? true
    try await secrets.setSecret(Self.secretPrefix + "values." + name, empty ? nil : try JSONEncoder().encode(saved))
  }

  /// The server's sign-in, while it is the one the setting names.
  func token(_ name: String) async -> GatewayToken? {
    guard let data = try? await secrets.secret(Self.secretPrefix + "token." + name), !data.isEmpty,
          let token = try? JSONDecoder().decode(GatewayToken.self, from: data),
          await signIns()[name] == token.signIn else { return nil }
    return token
  }

  /// Saves a new sign-in, after any other write, and names it current.
  func signIn(_ name: String, _ token: GatewayToken) async throws {
    try await writing.run {
      var token = token
      token.signIn = UUID().uuidString
      try await self.setToken(name, token)
      var signIns = await self.signIns()
      signIns[name] = token.signIn
      let current = await self.config()
      try await self.write(isEnabled: current.isEnabled, servers: current.servers, signIns: signIns)
    }
  }

  /// Forgets a sign-in everywhere, after any other write.
  func signOut(_ name: String) async throws {
    try await writing.run {
      try await self.setToken(name, nil)
      var signIns = await self.signIns()
      guard signIns.removeValue(forKey: name) != nil else { return }
      let current = await self.config()
      try await self.write(isEnabled: current.isEnabled, servers: current.servers, signIns: signIns)
    }
  }

  /// Saves a refreshed sign-in that couldn't be saved before, while its
  /// sign-in is still current.
  func keepToken(_ name: String, _ token: GatewayToken) async throws {
    try await writing.run {
      guard await self.signIns()[name] == token.signIn else { return }
      try await self.setToken(name, token)
    }
  }

  /// Saves a refreshed sign-in only while the one it replaces is still
  /// current: a sign-out or a new sign-in meanwhile wins. Returns what is
  /// current afterwards.
  func replaceToken(_ name: String, replacing old: GatewayToken, with new: GatewayToken) async throws -> GatewayToken? {
    try await writing.run {
      let current = await self.token(name)
      guard let current, current.accessToken == old.accessToken, current.refreshToken == old.refreshToken else { return current }
      try await self.setToken(name, new)
      return new
    }
  }

  private func setToken(_ name: String, _ token: GatewayToken?) async throws {
    try await secrets.setSecret(Self.secretPrefix + "token." + name, try token.map { try JSONEncoder().encode($0) })
  }

  // MARK: What a relay reaches

  /// A server with its secret values filled in and `${NAME}` references
  /// expanded from the server's environment; it fails naming what is missing.
  /// `forSettings` is for signing in and showing its sign-in: it reaches a
  /// server that is switched off, and leaves out a secret not entered yet.
  func resolved(_ name: String, forSettings: Bool = false) async throws -> ResolvedGatewayServer {
    let current = await config()
    guard current.isEnabled || forSettings else { throw GatewayFailure("The MCP gateway is off in Woven Matter.") }
    guard let server = current.servers.first(where: { $0.name == name }), server.isEnabled || forSettings else {
      throw GatewayFailure("\(name) is not in Woven Matter's MCP gateway, or is turned off there.")
    }
    let saved = await saved(name, for: server.transport)
    func fill(_ values: [GatewayValue]) throws -> [String: String] {
      var filled: [String: String] = [:]
      for value in values {
        if value.isSecret {
          guard let secret = saved.values[value.name] else {
            if forSettings { continue }
            throw GatewayFailure("\(name) needs \(value.name). Enter it in Woven Matter: Settings → MCP → MCP Gateway.")
          }
          filled[value.name] = secret
        } else {
          filled[value.name] = try Self.expand(value.value, server: name)
        }
      }
      return filled
    }
    switch server.transport {
    case .http(let url, let headers):
      let expanded = try Self.expand(url, server: name)
      guard let destination = gatewayCredentialDestination(expanded) else {
        throw GatewayFailure("\(name)'s address is not https, or http on this machine.")
      }
      return ResolvedGatewayServer(name: name, clientID: server.clientID, clientSecret: saved.clientSecret, issuer: server.issuer,
                                   transport: .http(url: destination, headers: try fill(headers)))
    case .command(let command, let arguments, let environment):
      // Arguments may name the server's own values, secrets included.
      let filled = try fill(environment)
      return ResolvedGatewayServer(name: name, clientID: nil, clientSecret: nil, issuer: nil,
                                   transport: .command(command: try Self.expand(command, server: name),
                                                       arguments: try arguments.map { try Self.expand($0, server: name, values: filled) },
                                                       environment: filled))
    }
  }

  /// The servers sessions are given now: none while the gateway is off.
  func launchNames() async -> [String] {
    let current = await config()
    guard current.isEnabled else { return [] }
    return current.servers.filter(\.isEnabled).map(\.name).filter(GatewayServer.isValidName)
  }

  // MARK: References

  /// `text` with each `${NAME}`, `${NAME:-default}` and `${env:NAME}` filled
  /// in from `values`, then the environment the server's children get.
  static func expand(_ text: String, server: String, values: [String: String] = [:]) throws -> String {
    try expanded(text, values: values, missing: {
      throw GatewayFailure("\(server) names \($0), which is not set where Woven Matter runs.")
    }) ?? text
  }

  static func expanded(_ text: String, values: [String: String] = [:], missing: (String) throws -> Void = { _ in }) rethrows -> String? {
    guard text.contains("${") else { return text }
    let environment = ChildProcess.environment().merging(values) { $1 }
    var result = ""
    var rest = Substring(text)
    while let start = rest.range(of: "${") {
      result += rest[..<start.lowerBound]
      guard let end = rest[start.upperBound...].firstIndex(of: "}") else {
        result += rest[start.lowerBound...]
        return result
      }
      var reference = String(rest[start.upperBound..<end])
      if reference.hasPrefix("env:") { reference.removeFirst(4) }
      var fallback: String?
      if let split = reference.range(of: ":-") {
        fallback = String(reference[split.upperBound...])
        reference = String(reference[..<split.lowerBound])
      }
      if let value = environment[reference], !value.isEmpty {
        result += value
      } else if let fallback {
        result += fallback
      } else {
        try missing(reference)
        return nil
      }
      rest = rest[rest.index(after: end)...]
    }
    return result + rest
  }
}

/// A gateway server as a relay reaches it, secrets included. Never sent anywhere.
struct ResolvedGatewayServer: Sendable, Equatable {
  enum Transport: Sendable, Equatable {
    case http(url: URL, headers: [String: String])
    case command(command: String, arguments: [String], environment: [String: String])
  }
  var name: String
  var clientID: String?
  var clientSecret: String?
  /// The issuer the person trusts with the client secret.
  var issuer: String?
  var transport: Transport
}

/// Woven Matter's sign-in to one URL server.
struct GatewayToken: Codable, Sendable {
  var accessToken: String
  var refreshToken: String?
  /// Seconds since 1970.
  var expiresAt: Double?
  var tokenEndpoint: String
  var issuer: String
  var clientID: String
  /// A secret the server issued when Woven Matter registered with it.
  var issuedClientSecret: String?
  /// The client came from the server's settings, whose secret it uses.
  var configuredClient: Bool
  /// The token endpoint takes the client secret only as HTTP Basic.
  var basicAuth: Bool
  /// The address it was given for; another address needs a new sign-in.
  var url: String
  /// Which sign-in it is: the store names it when it saves a new one.
  var signIn = ""
}

struct GatewayFailure: Error, CustomStringConvertible {
  var description: String
  init(_ description: String) { self.description = description }
}

/// A lock held across awaits: each `run` waits for the one before it.
actor AsyncLock {
  private var held = false
  private var waiting: [CheckedContinuation<Void, Never>] = []

  func run<T: Sendable>(_ body: @Sendable () async throws -> T) async rethrows -> T {
    while held { await withCheckedContinuation { waiting.append($0) } }
    held = true
    defer {
      held = false
      if !waiting.isEmpty { waiting.removeFirst().resume() }
    }
    return try await body()
  }
}
