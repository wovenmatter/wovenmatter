import Foundation
import Synchronization
import WovenProtocol

/// The ChatGPT and Grok subscriptions on this machine: the sign-ins of the
/// Codex and Grok Build CLIs installed here. The CLIs keep and renew them.
/// This server only reads the current access token (Codex through its app
/// server, Grok Build from its sign-in file) and hands it to Pi Durable and
/// channels, which never renew it. A token near its end is renewed by asking
/// the harness to do it, in the background and one renewal at a time per
/// provider, while the token in hand is used. Only without a token to use does
/// anyone wait for a renewal. A failed renewal is tried again a minute later.
/// Nothing here writes a harness's files.
///
/// Claude's subscription is Claude Code's sign-in too, but Pi Durable and the
/// channels run Claude Code itself with it, so no token passes through here.
actor HarnessCredentials {
  enum Provider: String, CaseIterable, Sendable {
    case chatGPT = "openai-codex"
    case grok = "xai"

    /// The harness whose sign-in it is.
    var runtime: RuntimeKind { self == .chatGPT ? .codex : .grokBuild }
    var harnessName: String { self == .chatGPT ? "Codex" : "Grok Build" }
    var name: String { self == .chatGPT ? "ChatGPT" : "Grok" }
    /// The harness's CLI.
    var command: String { self == .chatGPT ? "codex" : "grok" }
    /// The harness catalog's device code sign-in, which works on any machine.
    var signInMethod: String { self == .chatGPT ? "chatgpt" : "grok-account" }
    /// How long before its end a token is renewed. Codex's last ten days and
    /// Grok's six hours, so either is renewed long before Pi Durable would need it.
    var renewal: TimeInterval { self == .chatGPT ? 24 * 3600 : 30 * 60 }

    init?(runtime: RuntimeKind) {
      guard let provider = Self.allCases.first(where: { $0.runtime == runtime }) else { return nil }
      self = provider
    }
  }

  /// A current access token and whose it is.
  struct Token: Sendable, Equatable {
    var access: String
    var expires: Date
    /// The account's email, when the harness names it.
    var account: String?
    /// The ChatGPT workspace, which Codex's token names.
    var accountID: String?

    /// The token as Pi Durable and channels take it: OAuth without a refresh
    /// token, so they cannot renew it.
    var piCredential: JSONValue {
      var fields: [String: JSONValue] = ["type": .string("oauth"), "access": .string(access),
                                         "expires": .integer(Int64(expires.timeIntervalSince1970 * 1000))]
      if let accountID { fields["accountId"] = .string(accountID) }
      if let account { fields["email"] = .string(account) }
      return .object(fields)
    }
  }

  enum Status: Sendable, Equatable {
    case notInstalled
    case signedOut
    case signedIn(account: String?)
    /// The harness is signed in with an API key, not the subscription.
    case apiKeyOnly
    /// The sign-in has ended: the harness could not renew it. Why, and that it needs doing again.
    case needsReconnect(String)
    /// The harness did not say how it is signed in, or its renewal did not finish,
    /// and no token is in hand. Asking again may do; why.
    case couldNotCheck(String)
  }

  struct Reading: Sendable, Equatable {
    var status: Status
    /// Set only while the sign-in has a token that has not expired.
    var token: Token?
  }

  /// How long after a failed renewal or read it is tried again.
  static let retryAfter: TimeInterval = 60
  /// How long a Codex reading is used before Codex is asked again, so a
  /// sign-in changed outside Woven Matter is noticed.
  static let codexKeptFor: TimeInterval = 300

  private enum Renewal: Sendable {
    case renewed(Token)
    /// The harness says the sign-in has ended.
    case ended(String)
    /// The renewal did not finish; it may another time.
    case failed(String)
  }

  nonisolated private let environment: [String: String]
  nonisolated private let home: URL
  private let scratch: URL
  /// Finds a harness CLI; the sign-in routes use it too.
  nonisolated let locate: @Sendable (String) -> String?
  private let now: @Sendable () -> Date
  private let updates = CLIUpdates.shared
  /// How long Codex's app server may take to answer a reading; a renewal may take twice as long.
  private let patience: Duration
  private var kept: [Provider: (reading: Reading, at: Date)] = [:]
  private var running: [Provider: (id: UUID, task: Task<Reading, Never>)] = [:]
  private var renewing: [Provider: (id: UUID, task: Task<Renewal, Never>)] = [:]
  /// The last renewal that failed, and the status it leaves when no token is in hand.
  private var failed: [Provider: (at: Date, status: Status)] = [:]
  /// Counts `forget`s, so what was begun before one is not kept after it.
  private var forgotten: [Provider: Int] = [:]
  /// Counts renewals, so a reading begun before one does not replace its token.
  private var renewals: [Provider: Int] = [:]

  /// Reads the CLIs' sign-ins under `home`, finding the CLIs with `locate`.
  /// Codex's app server is started in `scratch`.
  init(home: URL, scratch: URL, environment: [String: String] = ProcessInfo.processInfo.environment,
       locate: @escaping @Sendable (String) -> String? = { ChildProcess.find($0) },
       now: @escaping @Sendable () -> Date = { Date() }, patience: Duration = .seconds(15)) {
    self.home = home
    self.scratch = scratch
    self.environment = environment
    self.locate = locate
    self.now = now
    self.patience = patience
  }

  /// One that finds no harness: a server that reads no harness's sign-ins.
  static func nothing() -> HarnessCredentials {
    HarnessCredentials(home: FileManager.default.temporaryDirectory, scratch: FileManager.default.temporaryDirectory,
                       environment: [:], locate: { _ in nil })
  }

  /// The provider's current token, or nil when there is none to use. A token
  /// in hand that has not expired is returned at once; the harness is asked
  /// again, or renews one nearing its end, in the background. Without one
  /// this waits for the harness, unless `wait` is false.
  func current(_ provider: Provider, wait: Bool = true) async -> Token? {
    if let kept = kept[provider] {
      if isCurrent(kept.reading, at: kept.at, provider) { return kept.reading.token }
      if let token = kept.reading.token, token.expires > now() {
        reading(provider)
        return token
      }
    }
    let task = reading(provider)
    return wait ? await task.value.token : nil
  }

  /// How the provider's sign-in stands, asked of the harness now.
  func status(_ provider: Provider) async -> Status {
    await reading(provider).value.status
  }

  /// How the provider's sign-in stood when last asked, asking now only when it
  /// never has been or the answer is old.
  func lastStatus(_ provider: Provider) async -> Status {
    if let kept = kept[provider], now().timeIntervalSince(kept.at) < Self.codexKeptFor { return kept.reading.status }
    return await status(provider)
  }

  /// Forgets what was read, after a sign-in or sign-out: the next ask reads again
  /// and may renew at once.
  func forget(_ provider: Provider) {
    kept[provider] = nil
    failed[provider] = nil
    running[provider] = nil
    renewing[provider] = nil
    forgotten[provider, default: 0] += 1
  }

  /// Once no reading or renewal is under way; for tests.
  func settled() async {
    while true {
      if let task = running.values.first?.task {
        _ = await task.value
      } else if let task = renewing.values.first?.task {
        _ = await task.value
      } else {
        return
      }
    }
  }

  /// A renewal failed less than a minute ago, so none is tried yet; for tests.
  func renewalFailedRecently(_ provider: Provider) -> Bool { waiting(provider) }

  /// The reading under way, or a new one: one at a time per provider.
  @discardableResult
  private func reading(_ provider: Provider) -> Task<Reading, Never> {
    if let running = running[provider] { return running.task }
    let id = UUID(), generation = forgotten[provider, default: 0], renewal = renewals[provider, default: 0]
    let task = Task { () -> Reading in
      let result = await self.read(provider, generation: generation)
      self.finished(provider, reading: id, generation: generation, renewal: renewal, result)
      return result
    }
    running[provider] = (id, task)
    return task
  }

  private func finished(_ provider: Provider, reading id: UUID, generation: Int, renewal: Int, _ result: Reading) {
    if running[provider]?.id == id { running[provider] = nil }
    guard forgotten[provider, default: 0] == generation else { return }
    // A renewal that ended while this read was under way left a newer token.
    if renewals[provider, default: 0] != renewal, case .signedIn = result.status, let read = result.token,
       let newer = kept[provider]?.reading.token, newer.expires > read.expires { return }
    kept[provider] = (result, now())
  }

  /// A kept Codex reading stands for a while, unless its token now needs renewing
  /// and no renewal is under way or has just failed. Grok's file is read every time.
  private func isCurrent(_ reading: Reading, at time: Date, _ provider: Provider) -> Bool {
    guard provider == .chatGPT else { return false }
    let date = now()
    guard date.timeIntervalSince(time) < (reading.token == nil ? Self.retryAfter : Self.codexKeptFor) else { return false }
    guard let token = reading.token else { return true }
    return token.expires > date
      && (token.expires.timeIntervalSince(date) > provider.renewal || waiting(provider) || renewing[provider] != nil)
  }

  /// A renewal failed less than a minute ago.
  private func waiting(_ provider: Provider) -> Bool {
    failed[provider].map { now().timeIntervalSince($0.at) < Self.retryAfter } ?? false
  }

  private func read(_ provider: Provider, generation: Int) async -> Reading {
    // A harness being replaced is not one that is gone.
    if updates.isUpdating(provider.command) {
      return keptToken(provider) ?? Reading(status: .couldNotCheck("\(provider.harnessName) is being updated. Try again in a moment."))
    }
    guard let cli = locate(provider.command) else { return Reading(status: .notInstalled) }
    let found: Reading
    switch provider {
    case .chatGPT: found = await lookAtCodex(cli)
    case .grok: found = lookAtGrok()
    }
    guard case .signedIn(let account) = found.status else { return found }
    if let token = found.token, token.expires > now() {
      // Renewed in the background, so no one waits for it while this token lasts.
      if token.expires.timeIntervalSince(now()) <= provider.renewal, !waiting(provider) {
        renewal(provider, cli, from: token, generation: generation)
      }
      return found
    }
    // No token to use: the harness renews it now, unless it just failed to.
    if waiting(provider), let failed = failed[provider] { return Reading(status: failed.status) }
    switch await renewal(provider, cli, from: found.token, generation: generation).value {
    case .renewed(let token): return Reading(status: .signedIn(account: token.account ?? account), token: token)
    case .ended(let why): return Reading(status: .needsReconnect(why))
    case .failed(let why): return Reading(status: .couldNotCheck(why))
    }
  }

  /// The renewal under way, or a new one: one at a time per provider.
  @discardableResult
  private func renewal(_ provider: Provider, _ cli: String, from token: Token?, generation: Int) -> Task<Renewal, Never> {
    if let renewing = renewing[provider] { return renewing.task }
    let id = UUID()
    let task = Task { () -> Renewal in
      let result: Renewal
      switch provider {
      case .chatGPT: result = await self.renewCodex(cli, from: token)
      case .grok: result = await self.renewGrok(cli, from: token)
      }
      self.renewed(provider, id: id, generation: generation, result)
      return result
    }
    renewing[provider] = (id, task)
    return task
  }

  private func renewed(_ provider: Provider, id: UUID, generation: Int, _ result: Renewal) {
    if renewing[provider]?.id == id { renewing[provider] = nil }
    Self.log(provider, result)
    guard forgotten[provider, default: 0] == generation else { return }
    switch result {
    case .renewed(let token):
      failed[provider] = nil
      renewals[provider, default: 0] += 1
      kept[provider] = (Reading(status: .signedIn(account: token.account), token: token), now())
    case .ended(let why): failed[provider] = (now(), .needsReconnect(why))
    case .failed(let why): failed[provider] = (now(), .couldNotCheck(why))
    }
  }

  /// Each renewal in the server's log: whose, how it went and until when the new token lasts. Never a token.
  private static func log(_ provider: Provider, _ result: Renewal) {
    let outcome = switch result {
    case .renewed(let token): "renewed, now lasting until \(token.expires.formatted(.iso8601))"
    case .ended(let why): "ended: \(why)"
    case .failed(let why): "not renewed: \(why)"
    }
    FileHandle.standardError.write(Data("woven-server: \(provider.harnessName)'s \(provider.name) sign-in \(outcome)\n".utf8))
  }

  /// The token in hand when the harness cannot be asked, while it lasts.
  private func keptToken(_ provider: Provider) -> Reading? {
    guard let token = kept[provider]?.reading.token, token.expires > now() else { return nil }
    return Reading(status: .signedIn(account: token.account), token: token)
  }

  // MARK: Codex

  /// How Codex is signed in. A ChatGPT sign-in is `signedIn` even without a
  /// token or with an ended one; `read` then has Codex renew it.
  private func lookAtCodex(_ cli: String) async -> Reading {
    let auth: (method: String?, token: String?)
    do {
      auth = try await codexAuth(cli, renew: false)
    } catch {
      return keptToken(.chatGPT) ?? Reading(status: .couldNotCheck("Codex did not say how it is signed in: \(error)"))
    }
    guard let method = auth.method?.lowercased() else { return Reading(status: .signedOut) }
    guard method.hasPrefix("chatgpt") else { return Reading(status: .apiKeyOnly) }
    let token = auth.token.flatMap(Self.chatGPTToken)
    return Reading(status: .signedIn(account: token?.account), token: token)
  }

  private func renewCodex(_ cli: String, from token: Token?) async -> Renewal {
    let auth: (method: String?, token: String?)
    do {
      auth = try await codexAuth(cli, renew: true)
    } catch {
      return .failed("Codex did not finish renewing its ChatGPT sign-in: \(error)")
    }
    let ended = "Codex's ChatGPT sign-in has ended. Sign in again."
    guard auth.method?.lowercased().hasPrefix("chatgpt") == true else { return .ended(ended) }
    // Asked to renew, Codex has no token only when ChatGPT refused the renewal (a 400 or 401
    // from its token endpoint). Unreachable, failing or slow, Codex answers with the token it
    // had, so that is not an ended sign-in, only one not renewed this time.
    guard let renewed = auth.token.flatMap(Self.chatGPTToken) else { return .ended(ended) }
    if renewed.expires > now(), renewed.expires > token?.expires ?? .distantPast { return .renewed(renewed) }
    return .failed("Codex could not renew its ChatGPT sign-in. Check the connection and try again.")
  }

  /// Codex's own sign-in, from its app server's `getAuthStatus`: how it signs
  /// in and its current access token. With `renew` Codex renews the token
  /// first and keeps the new one in its own store. The app server is told to
  /// use OpenAI's models, whatever Codex is set up to use, because with
  /// another provider it reports no sign-in at all.
  private func codexAuth(_ cli: String, renew: Bool) async throws -> (method: String?, token: String?) {
    guard let use = updates.useNow(Provider.chatGPT.command) else { throw RuntimeError.failed("Codex is being updated.") }
    try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
    let child = try ChildProcess(executable: cli, arguments: ["app-server", "-c", "model_provider=openai"],
                                 directory: scratch.path, environment: childEnvironment(), use: use)
    let connection = ACPConnection(child: child)
    await connection.start(receive: { incoming in
      if case .request(let id, _, _) = incoming {
        await connection.respond(id, error: "Woven Matter is only reading the sign-in.", code: -32601)
      }
    }, ended: {})
    let patience = renew ? patience * 2 : patience
    do {
      _ = try await connection.request("initialize", .object(["clientInfo": .object([
        "name": .string(ACPProfile.clientName), "version": .string("1")])]), timeout: patience)
      await connection.notify("initialized", .object([:]))
      let status = try await connection.request("getAuthStatus", .object(["includeToken": .bool(true), "refreshToken": .bool(renew)]),
                                                timeout: patience)
      await connection.stop()
      return (status["authMethod"]?.string, status["authToken"]?.string)
    } catch {
      await connection.stop()
      throw error
    }
  }

  static func chatGPTToken(_ access: String) -> Token? {
    guard !access.isEmpty, let expires = jwtExpiry(access) else { return nil }
    return Token(access: access, expires: expires, account: chatGPTEmail(access), accountID: chatGPTAccountID(access))
  }

  // MARK: Grok

  /// Grok Build's sign-in file here.
  nonisolated var grokAuthFile: URL { Self.grokAuthFile(environment: environment, home: home) }
  private var grokFile: URL { grokAuthFile }

  /// Grok Build's sign-in, from its file. One with an ended token is
  /// `signedIn`; `read` then has Grok Build renew it.
  private func lookAtGrok() -> Reading {
    switch Self.grokToken(at: grokFile) {
    case .missing, .found(nil): return Reading(status: .signedOut)
    case .unreadable:
      // Perhaps caught while Grok Build writes it.
      return keptToken(.grok) ?? Reading(status: .couldNotCheck("Grok Build's sign-in file could not be read."))
    case .found(let token?): return Reading(status: .signedIn(account: token.account), token: token)
    }
  }

  private func renewGrok(_ cli: String, from token: Token?) async -> Renewal {
    // Grok Build renews a token it counts as ending within this many seconds, under its own
    // lock, and keeps it in its file. Less than a whole token's six hours, so the new one stands.
    // That run reports itself as not signed in, so its output says nothing; the file does.
    let left = token.map { Int($0.expires.timeIntervalSince(now())) } ?? 0
    var extra = childEnvironment()
    extra["GROK_AUTH_EARLY_INVALIDATION_SECS"] = String(min(max(left, 0) + 120, 6 * 3600 - 60))
    guard let use = updates.useNow(Provider.grok.command) else { return .failed("Grok Build is being updated. Try again in a moment.") }
    defer { use.end() }
    let run = await ChildProcess.run(cli, ["models"], directory: home.path, environment: extra, timeout: patience * 2)
    if case .found(let renewed?) = Self.grokToken(at: grokFile), renewed.expires > now(),
       renewed.expires > token?.expires ?? .distantPast {
      return .renewed(renewed)
    }
    // Grok Build says nothing that tells an ended sign-in from one it could not reach,
    // so a renewal that did not happen may happen another time.
    if run.status == -1 { return .failed("Grok Build did not finish renewing its sign-in.") }
    return .failed("Grok Build could not renew its sign-in. Check the connection and try again, or sign in again.")
  }

  enum FileReading: Equatable {
    case missing
    case unreadable
    /// The file's sign-in, or nil when it holds none.
    case found(Token?)
  }

  /// Grok Build's sign-in file: `GROK_AUTH_PATH`, else `auth.json` in
  /// `GROK_HOME` or `~/.grok`.
  static func grokAuthFile(environment: [String: String], home: URL) -> URL {
    if let path = environment["GROK_AUTH_PATH"], !path.isEmpty { return URL(fileURLWithPath: path) }
    let folder = environment["GROK_HOME"].flatMap { $0.isEmpty ? nil : URL(fileURLWithPath: $0) }
      ?? home.appendingPathComponent(".grok")
    return folder.appendingPathComponent("auth.json")
  }

  static func grokToken(at file: URL) -> FileReading {
    guard FileManager.default.fileExists(atPath: file.path) else { return .missing }
    guard let data = try? Data(contentsOf: file), let json = try? Wire.decoder.decode(JSONValue.self, from: data),
          let entries = json.objectValue else { return .unreadable }
    return .found(grokToken(entries))
  }

  /// Its one sign-in, an entry keyed by the issuer and client, with the
  /// access token as `key`. An entry whose end cannot be read is no sign-in.
  static func grokToken(_ entries: [String: JSONValue]) -> Token? {
    for (_, entry) in entries.sorted(by: { $0.key < $1.key }) {
      guard let key = entry["key"]?.string, !key.isEmpty,
            let expires = jwtExpiry(key) ?? ProviderLimits.isoDate(entry["expires_at"]?.string) else { continue }
      return Token(access: key, expires: expires, account: entry["email"]?.string, accountID: nil)
    }
    return nil
  }

  // MARK: Helpers

  /// The harnesses' own places, passed on to the CLIs this starts, which may
  /// never open a browser.
  private func childEnvironment() -> [String: String] {
    environment.filter { ["CODEX_HOME", "GROK_HOME", "GROK_AUTH_PATH"].contains($0.key) }
      .merging(["BROWSER": "/usr/bin/false", "NO_OPEN_BROWSER": "1"]) { _, guarded in guarded }
  }

  /// The claims of a JWT.
  static func jwtClaims(_ token: String?) -> JSONValue? {
    let parts = token?.split(separator: ".", omittingEmptySubsequences: false) ?? []
    guard parts.count == 3 else { return nil }
    var payload = parts[1].replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
    payload += String(repeating: "=", count: (4 - payload.count % 4) % 4)
    guard let data = Data(base64Encoded: payload) else { return nil }
    return try? Wire.decoder.decode(JSONValue.self, from: data)
  }

  static func jwtExpiry(_ token: String?) -> Date? {
    guard let seconds = jwtClaims(token)?["exp"]?.double, seconds > 0 else { return nil }
    return Date(timeIntervalSince1970: seconds)
  }

  static func chatGPTEmail(_ token: String?) -> String? {
    jwtClaims(token)?["https://api.openai.com/profile"]?["email"]?.string
  }

  static func chatGPTAccountID(_ token: String?) -> String? {
    jwtClaims(token)?["https://api.openai.com/auth"]?["chatgpt_account_id"]?.string
  }
}

/// Where Codex's and Grok Build's runtimes read their sign-ins: the server's
/// `HarnessCredentials`, set once the server has made it.
final class HarnessCredentialSource: Sendable {
  private let credentials = Mutex<HarnessCredentials?>(nil)

  func attach(_ credentials: HarnessCredentials) { self.credentials.withLock { $0 = credentials } }
  var current: HarnessCredentials? { credentials.withLock { $0 } }
}
