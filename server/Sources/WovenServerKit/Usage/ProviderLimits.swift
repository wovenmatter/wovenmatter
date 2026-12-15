import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
import WovenLibrary
import WovenProtocol

/// Live plan limits of every account this machine holds: Woven Matter's own
/// sign-ins (the ChatGPT subscription; the Claude subscription, which is
/// Claude Code's; the synced OpenCode Go and OpenRouter keys) and the
/// harnesses' own (Codex, Grok Build and OpenCode). Each provider is asked
/// what is left the way its own app asks, so a plan shows only the windows it
/// has. Nothing is stored and nothing signs in anew. An account held twice
/// here is one; the Usage page joins the machines' answers the same way.
struct ProviderLimits: Sendable {
  let secrets: Secrets
  let pi: PiDurableRuntime?
  /// Where Codex and Grok are started to be asked. Nothing is kept there.
  let scratch: URL
  var home = FileManager.default.homeDirectoryForCurrentUser
  var environment = ProcessInfo.processInfo.environment

  /// How long one provider may take before it is reported as not answering.
  static let patience = 30.0
  /// Woven Matter's ChatGPT subscription, as Pi Durable names it.
  static let chatGPTSubscription = "openai-codex"

  func read() async -> [UsageLimit] {
    async let fromPi = timed("ChatGPT and Claude") { await self.fromPi() }
    async let codex = timed("Codex") { await self.codexCLI().map { [$0] } ?? [] }
    async let grok = timed("Grok") { await self.grok().map { [$0] } ?? [] }
    async let openCode = timed("OpenCode Go") { await self.openCodeGo() }
    async let openRouter = timed("OpenRouter") { await self.openRouter().map { [$0] } ?? [] }
    let all = await fromPi + codex + grok + openCode + openRouter
    return UsageLimit.merged([(machineID: "", limits: all)]).map(\.limit)
  }

  private func timed(_ name: String, _ body: @escaping @Sendable () async -> [UsageLimit]) async -> [UsageLimit] {
    await firstOf(seconds: Self.patience, or: []) { await body() }
  }

  // MARK: ChatGPT and Claude, through Pi Durable

  /// Woven Matter's ChatGPT subscription, its token renewed by Pi Durable when
  /// it has expired, and Claude Code's limits, which only its SDK reads.
  private func fromPi() async -> [UsageLimit] {
    guard let pi else { return [] }
    let chatGPT = (try? await secrets.subscription(Self.chatGPTSubscription)) ?? nil
    var credentials: [String: JSONValue] = [:]
    if let chatGPT { credentials[Self.chatGPTSubscription] = chatGPT }
    let request = JSONValue.object(["action": .string("limits"), "credentials": .object(credentials)])
    // Pi Durable gives up on Claude Code before this, so a slow Claude never costs the ChatGPT reading.
    let answer: Result<JSONValue, any Error>? = await firstOf(seconds: Self.patience - 3, or: nil) {
      do { return .success(try await pi.control(request, events: { _ in }, answers: nil)) } catch { return .failure(error) }
    }
    guard case .success(let result) = answer else {
      guard let chatGPT else { return [] }
      let why = if case .failure(let error) = answer { "\(error)" } else { "it did not answer in time." }
      return [Self.codexFailure(email: Self.chatGPTEmail(chatGPT["access"]?.string), accountID: chatGPT["accountId"]?.string,
                                error: "Pi Durable could not read the ChatGPT sign-in: " + why)]
    }
    if let chatGPT, let renewed = result["renewed"]?[Self.chatGPTSubscription], renewed != .null {
      try? await secrets.renewSubscription(Self.chatGPTSubscription, from: chatGPT, to: renewed)
    }
    var limits: [UsageLimit] = []
    if let reading = result["chatgpt"], reading != .null {
      limits.append(await chatGPTLimits(reading, credential: chatGPT))
    }
    if let reading = result["claude"], reading != .null, let limit = Self.claude(reading) {
      limits.append(limit)
    }
    return limits
  }

  private func chatGPTLimits(_ reading: JSONValue, credential: JSONValue?) async -> UsageLimit {
    let email = Self.chatGPTEmail(credential?["access"]?.string)
    let accountID = credential?["accountId"]?.string ?? Self.chatGPTAccountID(credential?["access"]?.string)
    guard let access = reading["access"]?.string else {
      return Self.codexFailure(email: email, accountID: accountID, error: reading["error"]?.string ?? "The ChatGPT sign-in could not be renewed.")
    }
    do {
      let usage = try await Self.fetchJSON(URL(string: "https://chatgpt.com/backend-api/wham/usage")!, bearer: access,
                                           headers: Self.chatGPTAccountID(access).map { ["ChatGPT-Account-Id": $0] } ?? [:])
      return Self.codex(wham: usage, now: Date())
    } catch {
      return Self.codexFailure(email: Self.chatGPTEmail(access) ?? email, accountID: Self.chatGPTAccountID(access) ?? accountID,
                               error: "\(error)")
    }
  }

  // MARK: Codex

  /// The Codex CLI's own sign-in, asked through its app server as Codex asks
  /// it, so Codex renews its own token.
  private func codexCLI() async -> UsageLimit? {
    guard let codex = ChildProcess.find("codex", path: environment["PATH"]) else { return nil }
    do {
      return try await ask(codex, ["app-server"]) { connection in
        _ = try await connection.request("initialize", .object(["clientInfo": .object(["name": .string(ACPProfile.clientName),
                                                                                         "version": .string("1")])]),
                                         timeout: .seconds(Self.patience))
        await connection.notify("initialized", .object([:]))
        let account = try await connection.request("account/read", .object([:]), timeout: .seconds(Self.patience))["account"]
        guard account?["type"]?.string == "chatgpt" else { return nil }
        let email = account?["email"]?.string
        do {
          let read = try await connection.request("account/rateLimits/read", .null, timeout: .seconds(Self.patience))
          return Self.codex(appServer: read, email: email, plan: account?["planType"]?.string, now: Date())
        } catch {
          return Self.codexFailure(email: email, accountID: nil, error: "Codex did not report its limits: \(error)")
        }
      }
    } catch {
      return Self.codexFailure(email: nil, accountID: nil, error: "Codex did not report its limits: \(error)")
    }
  }

  /// One Codex limit window, wherever it was read.
  struct CodexWindow: Equatable {
    var usedPercent: Double
    var minutes: Int?
    var resetsAt: Date?
  }

  /// Codex's windows. Primary and secondary are places, not lengths: without
  /// a length a paid plan's are five hours and a week, a free or Go plan's
  /// first one a month. Only the main Codex allowance is shown.
  static func codexWindows(primary: CodexWindow?, secondary: CodexWindow?, planType: String?,
                           individual: (remainingPercent: Double, resetsAt: Date?)? = nil) -> [UsageLimit.Window] {
    let monthlyPlan = planType == "free" || planType == "go"
    var windows: [UsageLimit.Window] = []
    for (id, window, fallback) in [("primary", primary, monthlyPlan ? 30 * 24 * 60 : 5 * 60), ("secondary", secondary, 7 * 24 * 60)] {
      guard let window, window.usedPercent.isFinite else { continue }
      let minutes = window.minutes ?? fallback
      windows.append(UsageLimit.Window(id: id, label: windowLabel(minutes: minutes), usedPercent: clamp(window.usedPercent),
                                       windowMinutes: minutes, resetsAt: window.resetsAt))
    }
    if let individual, individual.remainingPercent.isFinite {
      windows.append(UsageLimit.Window(id: "individual", label: "Monthly credit limit", usedPercent: clamp(100 - individual.remainingPercent),
                                       windowMinutes: nil, resetsAt: individual.resetsAt))
    }
    return windows
  }

  /// Codex's app server's `account/rateLimits/read`.
  static func codex(appServer read: JSONValue, email: String?, plan: String?, now: Date) -> UsageLimit {
    // A snapshot for another limit (a model's own) never stands for the main allowance.
    var snapshot = read["rateLimitsByLimitId"]?["codex"] ?? read["rateLimits"]
    if let id = snapshot?["limitId"]?.string, id != "codex" { snapshot = nil }
    func window(_ raw: JSONValue?) -> CodexWindow? {
      guard let raw, let used = raw["usedPercent"]?.double else { return nil }
      return CodexWindow(usedPercent: used, minutes: raw["windowDurationMins"]?.int, resetsAt: epoch(raw["resetsAt"]))
    }
    let planType = snapshot?["planType"]?.string.flatMap { $0 == "unknown" ? nil : $0 } ?? plan
    let individual = snapshot?["individualLimit"].flatMap { raw in
      raw["remainingPercent"]?.double.map { (remainingPercent: $0, resetsAt: epoch(raw["resetsAt"])) }
    }
    let accountID = read["accountId"]?.string
    return UsageLimit(provider: "codex", account: codexAccount(accountID: accountID, email: email), accountLabel: email ?? "ChatGPT",
                      plan: codexPlan(planType),
                      windows: codexWindows(primary: window(snapshot?["primary"]), secondary: window(snapshot?["secondary"]),
                                            planType: planType, individual: individual),
                      checkedAt: now)
  }

  /// ChatGPT's own usage reply (`wham/usage`), which the ChatGPT subscription reads.
  static func codex(wham usage: JSONValue, now: Date) -> UsageLimit {
    func window(_ raw: JSONValue?) -> CodexWindow? {
      guard let raw, let used = raw["used_percent"]?.double else { return nil }
      return CodexWindow(usedPercent: used, minutes: raw["limit_window_seconds"]?.int.map { $0 / 60 }, resetsAt: epoch(raw["reset_at"]))
    }
    let planType = usage["plan_type"]?.string
    let email = usage["email"]?.string
    return UsageLimit(provider: "codex", account: codexAccount(accountID: usage["account_id"]?.string, email: email),
                      accountLabel: email ?? "ChatGPT", plan: codexPlan(planType),
                      windows: codexWindows(primary: window(usage["rate_limit"]?["primary_window"]),
                                            secondary: window(usage["rate_limit"]?["secondary_window"]), planType: planType),
                      checkedAt: now)
  }

  private static func codexFailure(email: String?, accountID: String?, error: String) -> UsageLimit {
    UsageLimit(provider: "codex", account: codexAccount(accountID: accountID, email: email),
               accountLabel: email ?? "ChatGPT", error: error)
  }

  /// A ChatGPT account: its workspace and its person, as ChatGPT names them.
  /// Without the person it is unknown; without the workspace it starts with
  /// "/", and joins the one account of that person when only one is known.
  static func codexAccount(accountID: String?, email: String?) -> String {
    guard let email, !email.isEmpty else { return "" }
    return (accountID ?? "") + "/" + email.lowercased()
  }

  /// The plan as ChatGPT sells it.
  static func codexPlan(_ planType: String?) -> String? {
    guard let planType, !planType.isEmpty else { return nil }
    let names = ["free": "Free", "go": "Go", "plus": "Plus", "pro": "Pro", "prolite": "Pro Lite", "promax": "Pro Max",
                 "team": "Business", "business": "Business", "self_serve_business_usage_based": "Business",
                 "self_serve_business_prolite": "Business Premium", "enterprise": "Enterprise", "edu": "Edu"]
    return "ChatGPT " + (names[planType] ?? planType.replacingOccurrences(of: "_", with: " ").capitalized)
  }

  /// The claims of a ChatGPT access token, which is a JWT.
  private static func chatGPTClaims(_ token: String?) -> JSONValue? {
    let parts = token?.split(separator: ".") ?? []
    guard parts.count == 3 else { return nil }
    var payload = parts[1].replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
    payload += String(repeating: "=", count: (4 - payload.count % 4) % 4)
    guard let data = Data(base64Encoded: payload) else { return nil }
    return try? Wire.decoder.decode(JSONValue.self, from: data)
  }

  private static func chatGPTEmail(_ token: String?) -> String? {
    chatGPTClaims(token)?["https://api.openai.com/profile"]?["email"]?.string
  }

  private static func chatGPTAccountID(_ token: String?) -> String? {
    chatGPTClaims(token)?["https://api.openai.com/auth"]?["chatgpt_account_id"]?.string
  }

  // MARK: Claude

  /// Claude Code's limits as Pi Durable read them through its SDK: the five
  /// hours and the week, a model's own weekly allowance ("Weekly · Fable"),
  /// and extra usage when it is turned on. A window the plan lacks is absent.
  static func claude(_ reading: JSONValue) -> UsageLimit? {
    let email = reading["email"]?.string
    let account = email.map { [$0.lowercased(), reading["organization"]?.string ?? ""].joined(separator: "/") } ?? ""
    let plan = reading["plan"]?.string.map(claudePlan)
    if let error = reading["error"]?.string {
      return UsageLimit(provider: "claude", account: account, accountLabel: email ?? "Claude", plan: plan, error: error)
    }
    guard let limits = reading["rateLimits"], limits != .null else { return nil }
    var windows: [UsageLimit.Window] = []
    func add(_ id: String, _ label: String, _ raw: JSONValue?, minutes: Int?) {
      guard let raw, let used = raw["utilization"]?.double else { return }
      windows.append(UsageLimit.Window(id: id, label: label, usedPercent: clamp(used), windowMinutes: minutes,
                                       resetsAt: isoDate(raw["resets_at"]?.string)))
    }
    add("five_hour", windowLabel(minutes: 5 * 60), limits["five_hour"], minutes: 5 * 60)
    add("seven_day", "Weekly", limits["seven_day"], minutes: 7 * 24 * 60)
    add("seven_day_opus", "Weekly · Opus", limits["seven_day_opus"], minutes: 7 * 24 * 60)
    add("seven_day_sonnet", "Weekly · Sonnet", limits["seven_day_sonnet"], minutes: 7 * 24 * 60)
    for scoped in limits["model_scoped"]?.array ?? [] {
      guard let name = scoped["display_name"]?.string, !name.isEmpty else { continue }
      let token = name.lowercased().replacingOccurrences(of: #"[^a-z0-9]+"#, with: "_", options: .regularExpression)
      add("seven_day_" + token, "Weekly · " + name, scoped, minutes: 7 * 24 * 60)
    }
    if let extra = limits["extra_usage"], extra["is_enabled"]?.bool == true {
      let used = extra["used_credits"]?.double, cap = extra["monthly_limit"]?.double
      let percent = used.flatMap { used in cap.flatMap { $0 > 0 ? used / $0 * 100 : nil } } ?? extra["utilization"]?.double
      if let percent {
        windows.append(UsageLimit.Window(id: "extra_usage", label: "Monthly extra usage", usedPercent: clamp(percent),
                                         windowMinutes: nil, resetsAt: nil))
      }
    }
    return UsageLimit(provider: "claude", account: account, accountLabel: email ?? "Claude", plan: plan, windows: windows)
  }

  /// "Claude Max" as it is; "max" as "Claude Max".
  private static func claudePlan(_ name: String) -> String {
    name.lowercased().hasPrefix("claude") ? name : "Claude " + name.capitalized
  }

  // MARK: Grok

  /// The Grok Build CLI's own sign-in, asked over its ACP extension for the
  /// plan's billing, which its own /usage shows. Who is signed in comes from
  /// its sign-in file; only the account's names are read from it.
  private func grok() async -> UsageLimit? {
    guard let grok = ChildProcess.find("grok", path: environment["PATH"]), let account = grokAccount() else {
      // Only Grok Build reports the limits, and giving it Woven Matter's own sign-in could renew that
      // sign-in in Grok Build's files and end it in Woven Matter. So that sign-in alone says why.
      let woven = (try? await secrets.subscription("xai")) ?? nil
      guard woven != nil else { return nil }
      return UsageLimit(provider: "grok", account: "", accountLabel: "Grok",
                        error: "Grok's limits are read from Grok Build. Sign in to Grok Build on this machine to see them.")
    }
    do {
      return try await ask(grok, ["agent", "stdio"]) { connection in
        _ = try await connection.request("initialize", .object(["protocolVersion": .integer(1), "clientCapabilities": .object([:])]),
                                         timeout: .seconds(Self.patience))
        let billing = try await connection.request("_x.ai/billing", .object([:]), timeout: .seconds(Self.patience))
        return Self.grok(billing: billing, account: account, now: Date())
      }
    } catch {
      return UsageLimit(provider: "grok", account: account.id, accountLabel: account.label,
                        error: "Grok Build did not report its limits: \(error)")
    }
  }

  struct GrokAccount: Equatable {
    var id: String
    var label: String
  }

  /// Who Grok Build is signed in as, from `~/.grok/auth.json` (or
  /// `GROK_AUTH_PATH`). Nil when it is not signed in.
  func grokAccount() -> GrokAccount? {
    let path = environment["GROK_AUTH_PATH"].map { URL(fileURLWithPath: $0) } ?? home.appendingPathComponent(".grok/auth.json")
    guard let data = try? Data(contentsOf: path), let file = try? Wire.decoder.decode(JSONValue.self, from: data) else { return nil }
    return Self.grokAccount(file)
  }

  static func grokAccount(_ file: JSONValue) -> GrokAccount? {
    for (_, entry) in (file.objectValue ?? [:]).sorted(by: { $0.key < $1.key }) {
      guard let user = entry["user_id"]?.string, !user.isEmpty else { continue }
      let email = entry["email"]?.string
      return GrokAccount(id: [user, entry["team_id"]?.string ?? ""].joined(separator: "/"), label: email ?? "Grok")
    }
    return nil
  }

  /// Grok's billing reply: the plan's current period and how much of it is used.
  static func grok(billing: JSONValue, account: GrokAccount, now: Date) -> UsageLimit {
    let config = billing["config"]
    var windows: [UsageLimit.Window] = []
    if let period = config?["currentPeriod"], let start = isoDate(period["start"]?.string), let end = isoDate(period["end"]?.string), end > start {
      let minutes = Int(end.timeIntervalSince(start) / 60)
      // Grok leaves a zero out of its reply, as protobuf JSON does, so a
      // period it reports with no percentage has none of it used.
      let used = config?["creditUsagePercent"]?.double ?? config?["creditUsagePercent"]?["val"]?.double ?? 0
      let label = switch period["type"]?.string ?? "" {
      case let type where type.hasSuffix("WEEKLY"): "Weekly"
      case let type where type.hasSuffix("MONTHLY"): "Monthly"
      case let type where type.hasSuffix("DAILY"): "Daily"
      default: windowLabel(minutes: minutes)
      }
      windows.append(UsageLimit.Window(id: "period", label: label, usedPercent: clamp(used), windowMinutes: minutes, resetsAt: end))
    }
    return UsageLimit(provider: "grok", account: account.id, accountLabel: account.label,
                      plan: billing["subscription_tier"]?.string, windows: windows, checkedAt: now)
  }

  // MARK: OpenCode Go

  /// Every OpenCode Go key on this machine: Woven Matter's synced one and
  /// OpenCode's own (its database, and `auth.json` of older releases), each
  /// asked once. A key the provider refuses, or one without a Go
  /// subscription, is not an account here.
  private func openCodeGo() async -> [UsageLimit] {
    var keys: [String] = []
    if let key = (try? await secrets.apiKeys())?["opencode-go"], !key.isEmpty { keys.append(key) }
    for key in openCodeKeys() where !keys.contains(key) { keys.append(key) }
    var limits: [UsageLimit] = []
    for key in keys {
      if let limit = await openCodeGo(key: key) { limits.append(limit) }
    }
    return limits
  }

  /// OpenCode's own stored keys for OpenCode Go (and its Zen key, which may carry a Go plan).
  func openCodeKeys() -> [String] {
    let dataHome = environment["XDG_DATA_HOME"].map { URL(fileURLWithPath: $0) } ?? home.appendingPathComponent(".local/share")
    let folder = dataHome.appendingPathComponent("opencode")
    var keys: [String] = []
    let database = folder.appendingPathComponent("opencode.db").path
    if FileManager.default.fileExists(atPath: database), let reader = try? ReadOnlyDatabase(path: database),
       let rows = try? reader.query("""
         SELECT value FROM credential WHERE integration_id IN ('opencode-go', 'opencode') AND active IS NOT 0
         ORDER BY integration_id = 'opencode-go' DESC, active DESC, time_created DESC
         """) {
      for row in rows {
        guard let text = row.text("value"), let stored = try? Wire.decoder.decode(JSONValue.self, from: Data(text.utf8)),
              stored["type"]?.string == "key", let key = stored["key"]?.string?.trimmingCharacters(in: .whitespaces), !key.isEmpty else { continue }
        // A key for a self-hosted OpenCode server is not an opencode.ai account.
        if let server = stored["metadata"]?["server"]?.string, !server.hasPrefix("https://opencode.ai/console") { continue }
        if !keys.contains(key) { keys.append(key) }
      }
    }
    if let data = try? Data(contentsOf: folder.appendingPathComponent("auth.json")),
       let auth = try? Wire.decoder.decode(JSONValue.self, from: data),
       auth["opencode-go"]?["type"]?.string == "api", let key = auth["opencode-go"]?["key"]?.string, !key.isEmpty, !keys.contains(key) {
      keys.append(key)
    }
    return keys
  }

  private func openCodeGo(key: String) async -> UsageLimit? {
    let account = Self.keyAccount("opencode-go", key)
    do {
      let usage = try await Self.fetchJSON(URL(string: "https://opencode.ai/zen/go/v1/usage")!, bearer: key)
      return Self.openCodeGo(usage: usage, account: account, now: Date())
    } catch let error as ProviderRefusal where error.signedOut {
      // A key the provider no longer takes, or one without a Go subscription, is no account.
      return nil
    } catch {
      return UsageLimit(provider: "opencode-go", account: account, accountLabel: "OpenCode Go", error: "\(error)")
    }
  }

  /// OpenCode Go's usage reply: its five-hour, weekly and monthly windows.
  static func openCodeGo(usage: JSONValue, account: String, now: Date) -> UsageLimit {
    var windows: [UsageLimit.Window] = []
    for (id, label, minutes) in [("rolling", windowLabel(minutes: 5 * 60), 5 * 60), ("weekly", "Weekly", 7 * 24 * 60),
                                 ("monthly", "Monthly", nil as Int?)] {
      guard let raw = usage["usage"]?[id], let used = raw["percent"]?.double else { continue }
      windows.append(UsageLimit.Window(id: id, label: label, usedPercent: clamp(used), windowMinutes: minutes,
                                       resetsAt: isoDate(raw["resetsAt"]?.string)))
    }
    return UsageLimit(provider: "opencode-go", account: account, accountLabel: "OpenCode Go", windows: windows, checkedAt: now)
  }

  // MARK: OpenRouter

  /// The synced OpenRouter key, unless OpenRouter refuses it.
  private func openRouter() async -> UsageLimit? {
    guard let key = (try? await secrets.apiKeys())?["openrouter"], !key.isEmpty else { return nil }
    let account = Self.keyAccount("openrouter", key)
    do {
      let data = try await Self.fetchJSON(URL(string: "https://openrouter.ai/api/v1/key")!, bearer: key)["data"]
      let limit = data?["limit"]?.double
      var windows: [UsageLimit.Window] = []
      if let limit, limit > 0, let remaining = data?["limit_remaining"]?.double {
        windows.append(UsageLimit.Window(id: "key_cap", label: "API key cap", usedPercent: Self.clamp((limit - remaining) / limit * 100),
                                         windowMinutes: nil, resetsAt: nil))
      }
      return UsageLimit(provider: "openrouter", account: account, accountLabel: data?["label"]?.string ?? "OpenRouter", windows: windows,
                        spent: data?["usage"]?.double, limit: limit)
    } catch let error as ProviderRefusal where error.signedOut {
      return nil
    } catch {
      return UsageLimit(provider: "openrouter", account: account, accountLabel: "OpenRouter", error: "\(error)")
    }
  }

  // MARK: Helpers

  /// The same name for a key on every machine, without the key.
  static func keyAccount(_ provider: String, _ key: String) -> String {
    "key:" + SHA256.hash(data: Data((provider + "\u{0}" + key).utf8)).prefix(12).map { String(format: "%02x", $0) }.joined()
  }

  /// A short label for a window `minutes` long.
  static func windowLabel(minutes: Int) -> String {
    switch minutes {
    case ..<60: "\(minutes)-minute"
    case ..<(24 * 60): minutes % 60 == 0 ? "\(minutes / 60)-hour" : "\(minutes)-minute"
    case ..<(2 * 24 * 60): "Daily"
    case ..<(7 * 24 * 60): "\(minutes / (24 * 60))-day"
    case ..<(28 * 24 * 60): "Weekly"
    default: "Monthly"
    }
  }

  static func clamp(_ percent: Double) -> Double { min(100, max(0, percent)) }

  private static func epoch(_ value: JSONValue?) -> Date? {
    guard let seconds = value?.double, seconds > 0 else { return nil }
    return Date(timeIntervalSince1970: seconds)
  }

  /// An ISO 8601 time, with or without fractions of a second of any length.
  static func isoDate(_ text: String?) -> Date? {
    guard let text else { return nil }
    if let date = ISO8601DateFormatter().date(from: text) { return date }
    guard let range = text.range(of: #"\.\d+"#, options: .regularExpression) else { return nil }
    let fraction = Double("0" + text[range]) ?? 0
    return ISO8601DateFormatter().date(from: text.replacingCharacters(in: range, with: "")).map { $0.addingTimeInterval(fraction) }
  }

  /// Starts `executable` in the scratch folder, talks JSON-RPC with it over
  /// stdio through `body`, and stops it, its children too.
  private func ask(_ executable: String, _ arguments: [String],
                   _ body: @escaping @Sendable (ACPConnection) async throws -> UsageLimit?) async throws -> UsageLimit? {
    try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
    let child = try ChildProcess(executable: executable, arguments: arguments, directory: scratch.path, environment: [:])
    let connection = ACPConnection(child: child)
    await connection.start(receive: { incoming in
      // Nothing is run for it: a question it asks is refused.
      if case .request(let id, _, _) = incoming { await connection.respond(id, error: "Woven Matter is only reading limits.", code: -32601) }
    }, ended: {})
    // One deadline for all its answers, before the reading's own: the process is then stopped,
    // which ends any answer still awaited, so it never outlives the reading.
    let deadline = Task {
      try await Task.sleep(for: .seconds(Self.patience - 3))
      await connection.stop()
    }
    defer { deadline.cancel() }
    do {
      let result = try await body(connection)
      await connection.stop()
      return result
    } catch {
      await connection.stop()
      throw error
    }
  }

  struct ProviderRefusal: Error, CustomStringConvertible {
    var status: Int
    /// The key or token is not signed in to an account the provider will read.
    var signedOut: Bool { status == 401 || status == 403 }
    var description: String {
      signedOut ? "The provider refused the sign-in. Sign in again." : "The provider answered HTTP \(status)."
    }
  }

  static func fetchJSON(_ url: URL, bearer: String, headers: [String: String] = [:]) async throws -> JSONValue {
    var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
    request.setValue("Bearer \(bearer)", forHTTPHeaderField: "Authorization")
    request.setValue("Woven Matter", forHTTPHeaderField: "User-Agent")
    for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
    let (data, response) = try await URLSession.shared.data(for: request)
    let status = (response as? HTTPURLResponse)?.statusCode ?? 0
    guard status == 200 else { throw ProviderRefusal(status: status) }
    return try Wire.decoder.decode(JSONValue.self, from: data)
  }
}
