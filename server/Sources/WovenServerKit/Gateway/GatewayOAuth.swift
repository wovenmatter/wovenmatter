import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import Synchronization
import WovenProtocol
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// Woven Matter's own sign-in to the gateway's URL servers: MCP authorization
/// (RFC 9728 resource metadata, RFC 8414 server metadata, RFC 7591
/// registration, PKCE), returning to a listener on this machine. The tokens
/// are sealed in the library for every machine, so one sign-in serves every
/// machine's sessions, and only the relay reads them.
actor GatewayOAuth {
  private let store: GatewayStore
  private var discovered: [String: (at: Date, value: Discovery?)] = [:]
  private var pending: [String: Task<Void, any Error>] = [:]
  private var refreshing: [String: Task<GatewayToken?, Never>] = [:]

  init(store: GatewayStore) { self.store = store }

  struct Discovery: Sendable {
    var issuer: String
    var authorizationEndpoint: String
    var tokenEndpoint: String
    var registrationEndpoint: String?
    var scopes: [String]
    var basicAuthOnly: Bool
  }

  private static let refreshMargin: TimeInterval = 5 * 60
  private static let signInLimit: Duration = .seconds(600)

  // MARK: Status

  func status(_ server: ResolvedGatewayServer) async -> GatewaySignIn? {
    guard case .http(let url, _) = server.transport else { return nil }
    if await accessToken(server) != nil { return .signedIn }
    if await discover(url) != nil { return .signedOut }
    if await answers(url) { return .noSignIn }
    discovered[url.absoluteString] = nil
    return .unreachable
  }

  /// Whether anything answers at the address. HEAD, since a GET to an MCP
  /// endpoint may open an event stream; even a 405 is an answer.
  private func answers(_ url: URL) async -> Bool {
    var request = URLRequest(url: url)
    request.httpMethod = "HEAD"
    return (try? await GatewayHTTP.send(request, timeout: 8)) != nil
  }

  // MARK: Discovery

  private func metadata(_ text: String) async -> [String: Any]? {
    guard let url = gatewayCredentialDestination(text) else { return nil }
    guard let answer = try? await GatewayHTTP.json(URLRequest(url: url), timeout: 8), answer.status == 200 else { return nil }
    return answer.body
  }

  /// A server may name its resource metadata only in the challenge to a
  /// request without a token. Only an address on its own origin is followed.
  private func challengedMetadata(_ resource: URL) async -> [String: Any]? {
    guard let answer = try? await GatewayHTTP.send(URLRequest(url: resource), timeout: 8), answer.status == 401,
          let challenge = answer.header("www-authenticate"),
          let range = challenge.range(of: #"resource_metadata="([^"]+)""#, options: [.regularExpression, .caseInsensitive])
    else { return nil }
    let named = challenge[range].split(separator: "\"", omittingEmptySubsequences: false).dropFirst().first.map(String.init) ?? ""
    guard let url = gatewayCredentialDestination(named), Self.origin(url) == Self.origin(resource) else { return nil }
    return await metadata(url.absoluteString)
  }

  func discover(_ resource: URL) async -> Discovery? {
    let key = resource.absoluteString
    if let cached = discovered[key], Date().timeIntervalSince(cached.at) < 600 { return cached.value }
    let origin = Self.origin(resource)
    let path = resource.path == "/" ? "" : resource.path
    var protected = await metadata("\(origin)/.well-known/oauth-protected-resource\(path)")
    if protected == nil { protected = await metadata("\(origin)/.well-known/oauth-protected-resource") }
    if protected == nil { protected = await challengedMetadata(resource) }
    // A resource document naming another resource describes another server.
    if let named = protected?["resource"] as? String, !Self.sameIdentifier(named, key) {
      discovered[key] = (Date(), nil)
      return nil
    }
    let issuerText = (protected?["authorization_servers"] as? [Any])?.first as? String ?? origin
    guard let issuer = gatewayCredentialDestination(issuerText) else { return nil }
    let issuerOrigin = Self.origin(issuer)
    let issuerPath = issuer.path == "/" ? "" : issuer.path
    var server = await metadata("\(issuerOrigin)/.well-known/oauth-authorization-server\(issuerPath)")
    if server == nil { server = await metadata("\(issuerOrigin)/.well-known/openid-configuration\(issuerPath)") }
    if server == nil, !issuerPath.isEmpty { server = await metadata("\(issuerOrigin)\(issuerPath)/.well-known/openid-configuration") }
    let value = Self.discovery(issuer: issuerText, protected: protected, server: server)
    discovered[key] = (Date(), value)
    return value
  }

  private static func discovery(issuer: String, protected: [String: Any]?, server: [String: Any]?) -> Discovery? {
    // The metadata must name the issuer it was fetched for (RFC 8414 §3.3).
    guard let named = server?["issuer"] as? String, sameIdentifier(named, issuer) else { return nil }
    func endpoint(_ value: Any?) -> String? { (value as? String).flatMap(gatewayCredentialDestination)?.absoluteString }
    guard let authorization = endpoint(server?["authorization_endpoint"]), let token = endpoint(server?["token_endpoint"]) else { return nil }
    let methods = server?["token_endpoint_auth_methods_supported"] as? [String]
    return Discovery(issuer: issuer, authorizationEndpoint: authorization, tokenEndpoint: token,
                     registrationEndpoint: endpoint(server?["registration_endpoint"]),
                     scopes: (protected?["scopes_supported"] as? [String]) ?? [],
                     // RFC 8414 §2: without the list, the server takes client_secret_basic.
                     basicAuthOnly: methods.map { $0.contains("client_secret_basic") && !$0.contains("client_secret_post") } ?? true)
  }

  // MARK: Signing in

  /// Starts a sign-in and returns the page to approve on. The browser comes
  /// back to a listener on this machine, which finishes it; `finish` waits.
  func start(_ server: ResolvedGatewayServer) async throws -> String {
    guard case .http(let url, _) = server.transport else { throw GatewayFailure("\(server.name) runs as a command; it has no sign-in.") }
    discovered[url.absoluteString] = nil
    guard let discovery = await discover(url) else { throw GatewayFailure("\(server.name) doesn't offer a sign-in.") }
    let listener = try LoopbackListener()
    let redirect = "http://127.0.0.1:\(listener.port)/callback"
    let client: (id: String, secret: String?, configured: Bool)
    do {
      if let configured = server.clientID {
        client = (configured, server.clientSecret, true)
      } else if let registration = discovery.registrationEndpoint {
        let registered = try await register(server.name, endpoint: registration, redirect: redirect)
        client = (registered.id, registered.secret, false)
      } else {
        throw GatewayFailure("\(server.name) takes only a client registered with it. Add its OAuth client ID to the server.")
      }
    } catch {
      listener.close()
      throw error
    }
    let verifier = Self.randomText(32)
    let state = Self.randomText(16)
    let challenge = Self.base64URL(Data(SHA256.hash(data: Data(verifier.utf8))))
    guard var components = URLComponents(string: discovery.authorizationEndpoint) else {
      listener.close()
      throw GatewayFailure("\(server.name)'s sign-in page is not a valid address.")
    }
    var query = components.queryItems ?? []
    query += [URLQueryItem(name: "response_type", value: "code"), URLQueryItem(name: "client_id", value: client.id),
              URLQueryItem(name: "redirect_uri", value: redirect), URLQueryItem(name: "state", value: state),
              URLQueryItem(name: "code_challenge", value: challenge), URLQueryItem(name: "code_challenge_method", value: "S256"),
              URLQueryItem(name: "resource", value: url.absoluteString)]
    if !discovery.scopes.isEmpty { query.append(URLQueryItem(name: "scope", value: discovery.scopes.joined(separator: " "))) }
    // Google issues a refresh token only when asked for offline access.
    if components.host?.hasSuffix("google.com") == true {
      query += [URLQueryItem(name: "access_type", value: "offline"), URLQueryItem(name: "prompt", value: "consent")]
    }
    components.queryItems = query
    guard let page = components.url?.absoluteString else {
      listener.close()
      throw GatewayFailure("\(server.name)'s sign-in page is not a valid address.")
    }
    let name = server.name, store = store
    pending[name]?.cancel()
    pending[name] = Task {
      defer { listener.close() }
      let callback = try await listener.callback(limit: Self.signInLimit)
      guard callback["state"] == state else { throw GatewayFailure("That sign-in did not come from Woven Matter. Start again.") }
      guard let code = callback["code"] else {
        throw GatewayFailure(callback["error"] == "access_denied" ? "The sign-in to \(name) was declined." : "\(name) didn't finish the sign-in. Start again.")
      }
      let granted = try await Self.tokenRequest(name, endpoint: discovery.tokenEndpoint, form: [
        "grant_type": "authorization_code", "code": code, "redirect_uri": redirect, "code_verifier": verifier,
        "resource": url.absoluteString,
      ], client: (client.id, client.secret), basicAuth: discovery.basicAuthOnly)
      try Task.checkCancellation()
      try await store.setToken(name, GatewayToken(
        accessToken: granted.accessToken, refreshToken: granted.refreshToken, expiresAt: granted.expiresAt,
        tokenEndpoint: discovery.tokenEndpoint, issuer: discovery.issuer, clientID: client.id,
        issuedClientSecret: client.configured ? nil : client.secret, configuredClient: client.configured,
        basicAuth: discovery.basicAuthOnly, url: url.absoluteString))
    }
    return page
  }

  /// Waits for the sign-in started for `name`.
  func finish(_ name: String) async throws {
    guard let task = pending[name] else { throw GatewayFailure("Start the sign-in to \(name) again.") }
    defer { if pending[name] == task { pending[name] = nil } }
    try await task.value
  }

  func signOut(_ name: String) async throws {
    pending.removeValue(forKey: name)?.cancel()
    try await store.setToken(name, nil)
  }

  private func register(_ name: String, endpoint: String, redirect: String) async throws -> (id: String, secret: String?) {
    guard let url = URL(string: endpoint) else { throw GatewayFailure("\(name)'s sign-in server is not a valid address.") }
    var request = URLRequest(url: url)
    request.httpMethod = "POST"
    request.setValue("application/json", forHTTPHeaderField: "Content-Type")
    request.httpBody = try JSONSerialization.data(withJSONObject: [
      "client_name": "Woven Matter", "redirect_uris": [redirect], "grant_types": ["authorization_code", "refresh_token"],
      "response_types": ["code"], "token_endpoint_auth_method": "none",
    ])
    guard let answer = try? await GatewayHTTP.json(request), let id = answer.body?["client_id"] as? String else {
      throw GatewayFailure("\(name) didn't register Woven Matter as a client.")
    }
    return (id, answer.body?["client_secret"] as? String)
  }

  struct Granted: Sendable {
    var accessToken: String
    var refreshToken: String?
    var expiresAt: Double?
  }

  /// The sign-in server refused the grant itself (`invalid_grant`).
  struct Refused: Error, CustomStringConvertible {
    var name: String
    var description: String { "\(name) didn't accept the sign-in. Start again." }
  }

  private static func tokenRequest(_ name: String, endpoint: String, form: [String: String],
                                   client: (id: String, secret: String?), basicAuth: Bool) async throws -> Granted {
    guard let url = URL(string: endpoint) else { throw GatewayFailure("\(name)'s sign-in server is not a valid address.") }
    var fields = form
    fields["client_id"] = client.id
    var request = URLRequest(url: url)
    request.httpMethod = "POST"
    request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
    if let secret = client.secret {
      if basicAuth {
        let pair = "\(formEncoded(client.id)):\(formEncoded(secret))"
        request.setValue("Basic " + Data(pair.utf8).base64EncodedString(), forHTTPHeaderField: "Authorization")
      } else {
        fields["client_secret"] = secret
      }
    }
    request.httpBody = Data(fields.sorted { $0.key < $1.key }.map { "\(formEncoded($0.key))=\(formEncoded($0.value))" }
      .joined(separator: "&").utf8)
    let answer: (status: Int, body: [String: Any]?, headers: [String: String])
    do { answer = try await GatewayHTTP.json(request) } catch { throw GatewayFailure("Couldn't reach \(name)'s sign-in server.") }
    if answer.status == 200, let token = answer.body?["access_token"] as? String {
      let expiresIn = (answer.body?["expires_in"] as? NSNumber)?.doubleValue
      return Granted(accessToken: token, refreshToken: answer.body?["refresh_token"] as? String,
                     expiresAt: expiresIn.map { Date().timeIntervalSince1970 + $0 })
    }
    // Only the error code: some descriptions echo the request.
    let known: Set<String> = ["invalid_request", "invalid_client", "invalid_grant", "unauthorized_client",
                              "unsupported_grant_type", "invalid_scope", "access_denied", "server_error", "temporarily_unavailable"]
    let code = (answer.body?["error"] as? String).flatMap { known.contains($0) ? $0 : nil } ?? ""
    if code == "invalid_grant" { throw Refused(name: name) }
    throw GatewayFailure(code == "invalid_client"
      ? "\(name) didn't accept the client. Check its client ID and secret."
      : "\(name) didn't accept the sign-in\(code.isEmpty ? "" : " (\(code))"). Start again.")
  }

  // MARK: Tokens

  /// A token a request can carry now, refreshed when it is about to expire or
  /// the server just refused `refused`; nil without a usable sign-in.
  func accessToken(_ server: ResolvedGatewayServer, refused: String? = nil) async -> String? {
    if let running = refreshing[server.name] {
      let token = await running.value
      if refused == nil || token?.accessToken != refused { return token?.accessToken }
    }
    let task = Task { await self.fresh(server, refused: refused) }
    refreshing[server.name] = task
    let token = await task.value
    if refreshing[server.name] == task { refreshing[server.name] = nil }
    return token?.accessToken
  }

  private func fresh(_ server: ResolvedGatewayServer, refused: String?) async -> GatewayToken? {
    guard case .http(let url, _) = server.transport, let token = await store.token(server.name),
          token.url == url.absoluteString, Self.clientMatches(server, token) else { return nil }
    let now = Date().timeIntervalSince1970
    let rejected = refused != nil && refused == token.accessToken
    if !rejected, token.expiresAt.map({ $0 - now > Self.refreshMargin }) ?? true { return token }
    let stillGood = !rejected && (token.expiresAt.map { $0 > now } ?? false)
    guard let refreshToken = token.refreshToken else { return stillGood ? token : nil }
    do {
      let refreshed = try await Self.tokenRequest(server.name, endpoint: token.tokenEndpoint, form: [
        "grant_type": "refresh_token", "refresh_token": refreshToken, "resource": token.url,
      ], client: (token.clientID, token.issuedClientSecret ?? (token.configuredClient ? server.clientSecret : nil)),
         basicAuth: token.basicAuth)
      var next = token
      next.accessToken = refreshed.accessToken
      next.refreshToken = refreshed.refreshToken ?? token.refreshToken
      next.expiresAt = refreshed.expiresAt
      try? await store.setToken(server.name, next)
      return next
    } catch is Refused {
      // Another machine may have refreshed it first; its grant replaced this one.
      if let newer = await store.token(server.name), newer.refreshToken != refreshToken, newer.url == token.url {
        return newer
      }
      return stillGood ? token : nil
    } catch {
      return stillGood ? token : nil
    }
  }

  /// A sign-in serves the client it was given for.
  private static func clientMatches(_ server: ResolvedGatewayServer, _ token: GatewayToken) -> Bool {
    token.configuredClient ? server.clientID == token.clientID : server.clientID == nil
  }

  // MARK: Helpers

  private static func origin(_ url: URL) -> String {
    var components = URLComponents()
    components.scheme = url.scheme
    components.host = url.host
    components.port = url.port
    return components.string ?? ""
  }

  /// Equal as identifiers: RFC 8414 and 9728 compare them exactly, a trailing slash aside.
  private static func sameIdentifier(_ left: String, _ right: String) -> Bool {
    func trimmed(_ text: String) -> Substring { text.hasSuffix("/") ? text.dropLast() : Substring(text) }
    return trimmed(left) == trimmed(right)
  }

  private static func randomText(_ count: Int) -> String {
    var generator = SystemRandomNumberGenerator()
    return base64URL(Data((0..<count).map { _ in UInt8.random(in: .min ... .max, using: &generator) }))
  }

  private static func base64URL(_ data: Data) -> String {
    data.base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
      .replacingOccurrences(of: "=", with: "")
  }

  private static func formEncoded(_ text: String) -> String {
    text.addingPercentEncoding(withAllowedCharacters: .alphanumerics.union(CharacterSet(charactersIn: "-._~"))) ?? text
  }
}

/// One HTTP listener on 127.0.0.1 for a sign-in's return. It answers the
/// first request to `/callback` and gives its query; anything else is 404.
final class LoopbackListener: Sendable {
  let port: Int
  private let fd: Int32
  private let closed = Mutex(false)
  private let result = Mutex<(waiting: CheckedContinuation<[String: String], any Error>?, query: [String: String]?)>((nil, nil))

  init() throws {
    #if canImport(Glibc)
    let fd = socket(AF_INET, Int32(SOCK_STREAM.rawValue), 0)
    #else
    let fd = socket(AF_INET, SOCK_STREAM, 0)
    #endif
    guard fd >= 0 else { throw GatewayFailure("Woven Matter couldn't listen for the sign-in.") }
    var address = sockaddr_in()
    address.sin_family = sa_family_t(AF_INET)
    address.sin_port = 0
    address.sin_addr.s_addr = inet_addr("127.0.0.1")
    let bound = withUnsafePointer(to: &address) {
      $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
    }
    var length = socklen_t(MemoryLayout<sockaddr_in>.size)
    let named = withUnsafeMutablePointer(to: &address) {
      $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &length) }
    }
    guard bound == 0, named == 0, listen(fd, 8) == 0 else {
      closeDescriptor(fd)
      throw GatewayFailure("Woven Matter couldn't listen for the sign-in.")
    }
    self.fd = fd
    self.port = Int(UInt16(bigEndian: address.sin_port))
    Thread.detachNewThread { [self] in accepting() }
  }

  private func accepting() {
    while true {
      let client = accept(fd, nil, nil)
      if client < 0 {
        if errno == EINTR { continue }
        return
      }
      handle(client)
    }
  }

  private func handle(_ client: Int32) {
    defer { closeDescriptor(client) }
    var timeout = timeval(tv_sec: 5, tv_usec: 0)
    setsockopt(client, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
    var request = Data()
    var chunk = [UInt8](repeating: 0, count: 4096)
    while request.count < 16_384, request.range(of: Data("\r\n".utf8)) == nil {
      let count = read(client, &chunk, chunk.count)
      if count <= 0 { break }
      request.append(contentsOf: chunk[0..<count])
    }
    let line = String(decoding: request.prefix { $0 != 13 && $0 != 10 }, as: UTF8.self)
    let parts = line.split(separator: " ")
    guard parts.count >= 2, parts[0] == "GET", let components = URLComponents(string: String(parts[1])),
          components.path == "/callback" else {
      respond(client, status: "404 Not Found", body: "Not found.")
      return
    }
    var query: [String: String] = [:]
    for item in components.queryItems ?? [] { query[item.name] = item.value ?? "" }
    let finished = query["code"] != nil
    respond(client, status: "200 OK", body: finished
      ? "Signed in. You can close this tab and return to Woven Matter."
      : "The sign-in didn't finish. You can close this tab and start again in Woven Matter.")
    deliver(.success(query))
  }

  private func respond(_ client: Int32, status: String, body: String) {
    let page = "<!doctype html><meta charset=utf-8><title>Woven Matter</title><body style=\"font: 15px -apple-system, system-ui, sans-serif; margin: 48px\">\(body)</body>"
    let response = "HTTP/1.1 \(status)\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: \(page.utf8.count)\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n\(page)"
    _ = response.withCString { write(client, $0, strlen($0)) }
  }

  private func deliver(_ outcome: Result<[String: String], any Error>) {
    let waiting = result.withLock { state -> CheckedContinuation<[String: String], any Error>? in
      if case .success(let query) = outcome, state.query == nil { state.query = query }
      defer { state.waiting = nil }
      return state.waiting
    }
    waiting?.resume(with: outcome)
  }

  /// The callback's query, once the browser returns; fails after `limit`.
  func callback(limit: Duration) async throws -> [String: String] {
    let timer = Task {
      try await Task.sleep(for: limit)
      self.deliver(.failure(GatewayFailure("The sign-in took too long. Start again.")))
    }
    defer { timer.cancel() }
    return try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { continuation in
        let ready = result.withLock { state -> [String: String]? in
          if let query = state.query { return query }
          state.waiting = continuation
          return nil
        }
        if let ready { continuation.resume(returning: ready) }
      }
    } onCancel: {
      self.deliver(.failure(CancellationError()))
    }
  }

  func close() {
    let wasOpen = closed.withLock { closed -> Bool in defer { closed = true }; return !closed }
    guard wasOpen else { return }
    shutdown(fd, Int32(SHUT_RDWR))
    closeDescriptor(fd)
  }
}

private func closeDescriptor(_ fd: Int32) {
  #if canImport(Glibc)
  _ = Glibc.close(fd)
  #else
  _ = Darwin.close(fd)
  #endif
}
