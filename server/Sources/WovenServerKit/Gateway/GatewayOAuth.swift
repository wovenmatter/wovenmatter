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
  /// Refreshes under way, by server, address and client, so one runs at a time.
  private var refreshing: [String: Task<GatewayToken?, Never>] = [:]
  /// Rotated sign-ins whose save failed; this process keeps using them
  /// until one saves, since the issuer may have retired the old one.
  private var unsaved: [String: GatewayToken] = [:]
  /// Refresh tokens the issuer refused, so they are not sent again.
  private var refused: Set<String> = []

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
    guard case .http(let url, let headers) = server.transport else { return nil }
    if await accessToken(server) != nil { return .signedIn }
    // A key in its own header decides, whether or not it offers a sign-in.
    if headers.keys.contains(where: { $0.lowercased() == "authorization" }) {
      switch await probe(url, headers: headers) {
      case nil: return .unreachable
      case 401?, 403?: return .refused
      default: return .noSignIn
      }
    }
    if await discover(url) != nil { return .signedOut }
    switch await probe(url, headers: headers) {
    case nil:
      discovered[url.absoluteString] = nil
      return .unreachable
    case 401?, 403?: return .refused
    default: return .noSignIn
    }
  }

  /// The status an MCP handshake gets with the server's headers and no
  /// token; nil when nothing answers. A session it opens is closed again.
  private func probe(_ url: URL, headers: [String: String]) async -> Int? {
    var request = Self.handshake(url)
    for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
    guard let response = try? await GatewayHTTP.send(request, timeout: 8) else { return nil }
    if let session = response.header("mcp-session-id") {
      var close = URLRequest(url: url)
      close.httpMethod = "DELETE"
      for (name, value) in headers { close.setValue(value, forHTTPHeaderField: name) }
      close.setValue(session, forHTTPHeaderField: "Mcp-Session-Id")
      _ = try? await GatewayHTTP.send(close, timeout: 5)
    }
    return response.status
  }

  /// An MCP `initialize` as the first request a client makes.
  private static func handshake(_ url: URL) -> URLRequest {
    var request = URLRequest(url: url)
    request.httpMethod = "POST"
    request.setValue("application/json", forHTTPHeaderField: "Content-Type")
    request.setValue("application/json, text/event-stream", forHTTPHeaderField: "Accept")
    request.httpBody = Data(#"{"jsonrpc":"2.0","id":0,"method":"initialize","params":{"protocolVersion":"2025-06-18","capabilities":{},"clientInfo":{"name":"Woven Matter","version":"current"}}}"#.utf8)
    return request
  }

  // MARK: Discovery

  private func metadata(_ text: String) async -> [String: Any]? {
    guard let url = gatewayCredentialDestination(text) else { return nil }
    guard let answer = try? await GatewayHTTP.json(URLRequest(url: url), timeout: 8), answer.status == 200 else { return nil }
    return answer.body
  }

  /// A server may name its resource metadata only in the challenge to a
  /// handshake without a token. Only an address on its own origin is followed.
  private func challengedMetadata(_ resource: URL) async -> [String: Any]? {
    guard let answer = try? await GatewayHTTP.send(Self.handshake(resource), timeout: 8), answer.status == 401,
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
    guard let issuer = Self.destination(issuerText, for: resource) else { return nil }
    let issuerOrigin = Self.origin(issuer)
    let issuerPath = issuer.path == "/" ? "" : issuer.path
    var server = await metadata("\(issuerOrigin)/.well-known/oauth-authorization-server\(issuerPath)")
    if server == nil { server = await metadata("\(issuerOrigin)/.well-known/openid-configuration\(issuerPath)") }
    if server == nil, !issuerPath.isEmpty { server = await metadata("\(issuerOrigin)\(issuerPath)/.well-known/openid-configuration") }
    let value = Self.discovery(issuer: issuerText, protected: protected, server: server, resource: resource)
    discovered[key] = (Date(), value)
    return value
  }

  private static func discovery(issuer: String, protected: [String: Any]?, server: [String: Any]?, resource: URL) -> Discovery? {
    // The metadata must name the issuer it was fetched for (RFC 8414 §3.3).
    guard let named = server?["issuer"] as? String, sameIdentifier(named, issuer) else { return nil }
    func endpoint(_ value: Any?) -> String? { (value as? String).flatMap { destination($0, for: resource) }?.absoluteString }
    guard let authorization = endpoint(server?["authorization_endpoint"]), let token = endpoint(server?["token_endpoint"]) else { return nil }
    let methods = server?["token_endpoint_auth_methods_supported"] as? [String]
    return Discovery(issuer: issuer, authorizationEndpoint: authorization, tokenEndpoint: token,
                     registrationEndpoint: endpoint(server?["registration_endpoint"]),
                     scopes: (protected?["scopes_supported"] as? [String]) ?? [],
                     // RFC 8414 §2: without the list, the server takes client_secret_basic.
                     basicAuthOnly: methods.map { $0.contains("client_secret_basic") && !$0.contains("client_secret_post") } ?? true)
  }

  /// Whether a client secret from the server's settings may go to this
  /// issuer's token endpoint. The resource names the issuer, so discovery
  /// alone never decides: the issuer must be the one the person named, or,
  /// with none named, live on the server's own origin, with its token
  /// endpoint on the issuer's origin. Without a configured secret,
  /// everything sent there came from that issuer, and its metadata decides.
  private static func trusts(_ server: ResolvedGatewayServer, issuer: String, tokenEndpoint: String) -> Bool {
    guard server.clientSecret != nil, case .http(let url, _) = server.transport else { return true }
    if let pinned = server.issuer { return sameIdentifier(pinned, issuer) }
    guard let issuerURL = URL(string: issuer), let endpoint = URL(string: tokenEndpoint) else { return false }
    return origin(issuerURL) == origin(url) && origin(endpoint) == origin(issuerURL)
  }

  // MARK: Signing in

  /// Starts a sign-in and returns the page to approve on. The browser comes
  /// back to a listener on this machine, which finishes it; `finish` waits.
  func start(_ server: ResolvedGatewayServer) async throws -> String {
    guard case .http(let url, _) = server.transport else { throw GatewayFailure("\(server.name) runs as a command; it has no sign-in.") }
    discovered[url.absoluteString] = nil
    guard let discovery = await discover(url) else { throw GatewayFailure("\(server.name) doesn't offer a sign-in.") }
    guard Self.trusts(server, issuer: discovery.issuer, tokenEndpoint: discovery.tokenEndpoint) else {
      throw GatewayFailure("\(server.name) sends its sign-in to \(discovery.issuer), which Woven Matter won't give its client secret. Name that issuer in the server's OAuth client to trust it.")
    }
    let state = Self.randomText(16)
    let listener = try LoopbackListener(state: state)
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
      do {
        let callback = try await listener.callback(limit: Self.signInLimit)
        guard let code = callback["code"] else {
          throw GatewayFailure(callback["error"] == "access_denied" ? "The sign-in to \(name) was declined." : "\(name) didn't finish the sign-in. Start again.")
        }
        let granted = try await Self.tokenRequest(name, endpoint: discovery.tokenEndpoint, form: [
          "grant_type": "authorization_code", "code": code, "redirect_uri": redirect, "code_verifier": verifier,
          "resource": url.absoluteString,
        ], client: (client.id, client.secret), basicAuth: discovery.basicAuthOnly)
        try Task.checkCancellation()
        try await store.signIn(name, GatewayToken(
          accessToken: granted.accessToken, refreshToken: granted.refreshToken, expiresAt: granted.expiresAt,
          tokenEndpoint: discovery.tokenEndpoint, issuer: discovery.issuer, clientID: client.id,
          issuedClientSecret: client.configured ? nil : client.secret, configuredClient: client.configured,
          basicAuth: discovery.basicAuthOnly, url: url.absoluteString))
        self.forgetLocal(name)
        listener.answer("Signed in to \(name). You can close this tab and return to Woven Matter.")
      } catch {
        listener.answer("The sign-in to \(name) didn't finish. Return to Woven Matter to see why.")
        throw error
      }
    }
    return page
  }

  /// Waits for the sign-in started for `name`.
  func finish(_ name: String) async throws {
    guard let task = pending[name] else { throw GatewayFailure("Start the sign-in to \(name) again.") }
    defer { if pending[name] == task { pending[name] = nil } }
    try await task.value
  }

  /// Stops the sign-in started for `name`, closing its listener.
  func cancel(_ name: String) {
    pending.removeValue(forKey: name)?.cancel()
  }

  func signOut(_ name: String) async throws {
    pending.removeValue(forKey: name)?.cancel()
    try await store.signOut(name)
    forgetLocal(name)
  }

  private func forgetLocal(_ name: String) {
    unsaved[name] = nil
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

  /// A token a request to this server can carry now, refreshed when it is
  /// about to expire or the server just refused `refused`; nil without a
  /// usable sign-in for its address and client.
  func accessToken(_ server: ResolvedGatewayServer, refused: String? = nil) async -> String? {
    guard case .http(let url, _) = server.transport else { return nil }
    let key = [server.name, url.absoluteString, server.clientID ?? ""].joined(separator: "\n")
    // One refresh at a time per sign-in; a caller whose token was refused
    // waits for the running one, then checks again.
    while let running = refreshing[key] {
      let token = await running.value
      if let token, token.accessToken != refused, Self.serves(token, server) { return token.accessToken }
      if refreshing[key] == running { break }
    }
    let task = Task { await self.fresh(server, refused: refused) }
    refreshing[key] = task
    let token = await task.value
    if refreshing[key] == task { refreshing[key] = nil }
    guard let token, Self.serves(token, server) else { return nil }
    return token.accessToken
  }

  /// A sign-in serves the address and client it was given for.
  private static func serves(_ token: GatewayToken, _ server: ResolvedGatewayServer) -> Bool {
    guard case .http(let url, _) = server.transport, token.url == url.absoluteString else { return false }
    guard token.configuredClient ? server.clientID == token.clientID : server.clientID == nil else { return false }
    return trusts(server, issuer: token.issuer, tokenEndpoint: token.tokenEndpoint)
  }

  private func current(_ name: String) async -> GatewayToken? {
    if let held = unsaved[name] {
      guard (try? await store.keepToken(name, held)) != nil else { return held }
      unsaved[name] = nil
    }
    return await store.token(name)
  }

  private func fresh(_ server: ResolvedGatewayServer, refused: String?) async -> GatewayToken? {
    guard let token = await current(server.name), Self.serves(token, server) else { return nil }
    let now = Date().timeIntervalSince1970
    let rejected = refused != nil && refused == token.accessToken
    if !rejected, token.expiresAt.map({ $0 - now > Self.refreshMargin }) ?? true { return token }
    let stillGood = !rejected && (token.expiresAt.map { $0 > now } ?? false)
    guard let refreshToken = token.refreshToken, !self.refused.contains(refreshToken) else { return stillGood ? token : nil }
    do {
      let refreshed = try await Self.tokenRequest(server.name, endpoint: token.tokenEndpoint, form: [
        "grant_type": "refresh_token", "refresh_token": refreshToken, "resource": token.url,
      ], client: (token.clientID, token.issuedClientSecret ?? (token.configuredClient ? server.clientSecret : nil)),
         basicAuth: token.basicAuth)
      var next = token
      next.accessToken = refreshed.accessToken
      next.refreshToken = refreshed.refreshToken ?? token.refreshToken
      next.expiresAt = refreshed.expiresAt
      do {
        // A sign-out or a new sign-in while it waited wins over this refresh.
        let saved = try await store.replaceToken(server.name, replacing: token, with: next)
        return saved
      } catch {
        unsaved[server.name] = next
        return next
      }
    } catch is Refused {
      self.refused.insert(refreshToken)
      // Another machine may have refreshed first; its grant arrives by sync.
      for _ in 0..<3 {
        if let newer = await store.token(server.name), newer.refreshToken != refreshToken, Self.serves(newer, server) { return newer }
        try? await Task.sleep(for: .seconds(1))
      }
      return stillGood ? token : nil
    } catch {
      return stillGood ? token : nil
    }
  }

  // MARK: Helpers

  /// Where a remote server's sign-in may go: never to this machine, which
  /// only a server on this machine may name.
  private static func destination(_ text: String, for resource: URL) -> URL? {
    guard let url = gatewayCredentialDestination(text) else { return nil }
    if isLoopbackHost(url.host ?? ""), !isLoopbackHost(resource.host ?? "") { return nil }
    return url
  }

  private static func origin(_ url: URL) -> String {
    var components = URLComponents()
    components.scheme = url.scheme?.lowercased()
    components.host = url.host?.lowercased()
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

/// One HTTP listener on 127.0.0.1 for a sign-in's return. Only a request to
/// `/callback` with the sign-in's state ends the wait; its page is held until
/// the sign-in has saved or failed, so it says which.
final class LoopbackListener: Sendable {
  let port: Int
  private let fd: Int32
  private let state: String
  private let closed = Mutex(false)
  private struct Waiting {
    var continuation: CheckedContinuation<[String: String], any Error>?
    var outcome: Result<[String: String], any Error>?
    var page: String?
  }
  private let waiting = Mutex(Waiting())
  private let answered = DispatchSemaphore(value: 0)

  init(state: String) throws {
    self.state = state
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

  private var isClosed: Bool { closed.withLock { $0 } }

  /// Waits for connections a second at a time, so closing ends it. The
  /// socket is closed here, after the last poll, so a reused descriptor is
  /// never polled.
  private func accepting() {
    defer { closeDescriptor(fd) }
    while !isClosed {
      var watch = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
      let ready = poll(&watch, 1, 1000)
      if ready <= 0 { continue }
      let client = accept(fd, nil, nil)
      if client < 0 { continue }
      handle(client)
    }
  }

  private func handle(_ client: Int32) {
    defer { closeDescriptor(client) }
    var timeout = timeval(tv_sec: 5, tv_usec: 0)
    setsockopt(client, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
    #if canImport(Darwin)
    var one: Int32 = 1
    setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
    #endif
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
    // Another page can't end the sign-in: only its own state counts.
    guard query["state"] == state, deliver(.success(query)) else {
      respond(client, status: "400 Bad Request", body: "This isn't the sign-in Woven Matter is waiting for.")
      return
    }
    _ = answered.wait(timeout: .now() + 30)
    let page = waiting.withLock { $0.page } ?? "Return to Woven Matter to finish signing in."
    respond(client, status: "200 OK", body: page)
  }

  /// The page the browser is shown once the sign-in saved or failed.
  func answer(_ page: String) {
    waiting.withLock { $0.page = page }
    answered.signal()
  }

  private func respond(_ client: Int32, status: String, body: String) {
    let escaped = body.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
    let page = "<!doctype html><meta charset=utf-8><title>Woven Matter</title><body style=\"font: 15px -apple-system, system-ui, sans-serif; margin: 48px\">\(escaped)</body>"
    let response = Array("HTTP/1.1 \(status)\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: \(page.utf8.count)\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n\(page)".utf8)
    #if canImport(Glibc)
    _ = response.withUnsafeBytes { send(client, $0.baseAddress, $0.count, Int32(MSG_NOSIGNAL)) }
    #else
    _ = response.withUnsafeBytes { send(client, $0.baseAddress, $0.count, 0) }
    #endif
  }

  /// Settles the wait once; false when it was already settled.
  @discardableResult
  private func deliver(_ outcome: Result<[String: String], any Error>) -> Bool {
    let (settled, continuation) = waiting.withLock { state -> (Bool, CheckedContinuation<[String: String], any Error>?) in
      guard state.outcome == nil else { return (false, nil) }
      state.outcome = outcome
      defer { state.continuation = nil }
      return (true, state.continuation)
    }
    continuation?.resume(with: outcome)
    return settled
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
        let ready = waiting.withLock { state -> Result<[String: String], any Error>? in
          if let outcome = state.outcome { return outcome }
          state.continuation = continuation
          return nil
        }
        if let ready { continuation.resume(with: ready) }
      }
    } onCancel: {
      self.deliver(.failure(CancellationError()))
    }
  }

  func close() {
    let wasOpen = closed.withLock { closed -> Bool in defer { closed = true }; return !closed }
    guard wasOpen else { return }
    deliver(.failure(CancellationError()))
    answered.signal()
  }
}

private func closeDescriptor(_ fd: Int32) {
  #if canImport(Glibc)
  _ = Glibc.close(fd)
  #else
  _ = Darwin.close(fd)
  #endif
}
