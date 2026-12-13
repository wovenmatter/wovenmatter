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

/// Live plan limits of every account this machine holds: the harnesses'
/// sign-ins (Codex's, which is the ChatGPT subscription; Claude Code's, which
/// is the Claude subscription; Grok Build's, which is the Grok subscription;
/// OpenCode's) and the synced OpenCode Go and OpenRouter keys. Each provider is asked
/// what is left the way its own app asks, so a plan shows only the windows it
/// has. Nothing is stored and nothing signs in anew. An account held twice
/// here is one; the Usage page joins the machines' answers the same way.
struct ProviderLimits: Sendable {
  let secrets: Secrets
  let pi: PiDurableRuntime?
  /// Where Codex, Grok and Antigravity are started to be asked. Nothing is kept there.
  let scratch: URL
  var home = FileManager.default.homeDirectoryForCurrentUser
  var environment = ProcessInfo.processInfo.environment

  /// How long one provider may take before it is reported as not answering.
  static let patience = 30.0

  func read() async -> [UsageLimit] {
    async let fromPi = timed("Claude") { await self.claudeCode() }
    async let codex = timed("Codex") { await self.codexCLI().map { [$0] } ?? [] }
    async let grok = timed("Grok") { await self.grok().map { [$0] } ?? [] }
    async let openCode = timed("OpenCode Go") { await self.openCodeGo() }
    async let openRouter = timed("OpenRouter") { await self.openRouter().map { [$0] } ?? [] }
    async let antigravity = timed("Antigravity") { await self.antigravity().map { [$0] } ?? [] }
    let all = await fromPi + codex + grok + openCode + openRouter + antigravity
    return UsageLimit.merged([(machineID: "", limits: all)]).map(\.limit)
  }

  private func timed(_ name: String, _ body: @escaping @Sendable () async -> [UsageLimit]) async -> [UsageLimit] {
    await firstOf(seconds: Self.patience, or: []) { await body() }
  }

  // MARK: Claude, through Pi Durable

  /// Claude Code's limits, which only its SDK reads.
  private func claudeCode() async -> [UsageLimit] {
    guard let pi else { return [] }
    // Pi Durable gives up on Claude Code before this.
    let answer = await firstOf(seconds: Self.patience - 3, or: JSONValue?.none) {
      try? await pi.control(.object(["action": .string("limits")]))
    }
    guard let reading = answer?["claude"], reading != .null, let limit = Self.claude(reading) else { return [] }
    return [limit]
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
    guard let grok = ChildProcess.find("grok", path: environment["PATH"]), let account = grokAccount() else { return nil }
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

  /// Who Grok Build is signed in as, from its sign-in file. Nil when it is not signed in.
  func grokAccount() -> GrokAccount? {
    let path = HarnessCredentials.grokAuthFile(environment: environment, home: home)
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

  /// The synced OpenRouter key, unless OpenRouter refuses it: what the key
  /// itself reports, its cap and what it spent. The account's balance needs a
  /// management key, so it is not read.
  private func openRouter() async -> UsageLimit? {
    guard let key = (try? await secrets.apiKeys())?["openrouter"], !key.isEmpty else { return nil }
    let account = Self.keyAccount("openrouter", key)
    do {
      let reply = try await Self.fetchJSON(URL(string: "https://openrouter.ai/api/v1/key")!, bearer: key)
      return Self.openRouter(key: reply["data"] ?? .null, account: account)
    } catch let error as ProviderRefusal where error.signedOut {
      return nil
    } catch {
      return UsageLimit(provider: "openrouter", account: account, accountLabel: "API key", error: "\(error)")
    }
  }

  static func openRouter(key data: JSONValue, account: String) -> UsageLimit {
    var cap: UsageLimit.Cap?
    // Without what is left of it the cap says nothing about now (a cap that starts again each
    // period is not its lifetime spend), so it is not shown.
    if let limit = data["limit"]?.double, limit > 0, let remaining = data["limit_remaining"]?.double {
      let period = data["limit_reset"]?.string.flatMap { ["daily", "weekly", "monthly"].contains($0) ? $0 : nil }
      cap = UsageLimit.Cap(limit: limit, remaining: max(0, min(limit, remaining)), period: period)
    }
    let spending = [("usage_daily", "Spent today"), ("usage_weekly", "Spent this week"),
                    ("usage_monthly", "Spent this month"), ("usage", "Spent in all")]
      .compactMap { field, label in data[field]?.double.map { UsageLimit.Spend(label: label, dollars: $0) } }
    let name = data["label"]?.string ?? ""
    return UsageLimit(provider: "openrouter", account: account, accountLabel: name.isEmpty ? "API key" : name,
                      plan: data["is_free_tier"]?.bool == true ? "Free tier" : nil, cap: cap, spending: spending)
  }

  // MARK: Antigravity

  /// Antigravity's `agy usage --json`, with the CLI's own sign-in. Releases
  /// before 1.5.22 do not have it. Nil when agy is missing or not signed in.
  private func antigravity() async -> UsageLimit? {
    guard let agy = ChildProcess.find("agy", path: environment["PATH"]) else { return nil }
    let email = antigravityEmail()
    let account = email.map { "google:" + $0.lowercased() } ?? ""
    let label = email ?? "Antigravity"
    try? FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
    let result = await ChildProcess.run(agy, ["usage", "--json"], directory: scratch.path,
                                        environment: ["AGY_CLI_DISABLE_AUTO_UPDATE": "true"], mergeErrors: false,
                                        timeout: .seconds(Self.patience - 3))
    if result.status == 0, let limit = Self.antigravity(usage: result.output, account: account, label: label) { return limit }
    if result.errors.range(of: "please sign in", options: .caseInsensitive) != nil { return nil }
    let error = result.errors.contains(#"unexpected argument "usage""#)
      ? "Update Antigravity to 1.5.22 or newer to see its limits."
      : result.status == -1 ? "Antigravity did not answer in time." : "Antigravity did not report its limits."
    return UsageLimit(provider: "antigravity", account: account, accountLabel: label, error: error)
  }

  /// The Google account Antigravity's CLI is signed in as, when it keeps its
  /// sign-in in a file rather than the Keychain.
  func antigravityEmail() -> String? {
    let file = home.appendingPathComponent(".gemini/antigravity-cli/antigravity-oauth-token")
    guard let data = try? Data(contentsOf: file), let token = try? Wire.decoder.decode(JSONValue.self, from: data),
          let email = token["id_token_email"]?.string?.trimmingCharacters(in: .whitespaces), !email.isEmpty else { return nil }
    return email
  }

  /// Gemini and the other models (Claude and GPT) are metered apart, each
  /// with its own five-hour and weekly window.
  static func antigravity(usage output: String, account: String, label: String) -> UsageLimit? {
    guard let reply = try? Wire.decoder.decode(JSONValue.self, from: Data(output.utf8)), reply["status"]?.string == "SUCCESS",
          let groups = reply["command"]?["data"]?["groups"]?.array else { return nil }
    var windows: [UsageLimit.Window] = []
    for group in groups {
      let groupName = (group["name"]?.string ?? "").trimmingCharacters(in: .whitespaces)
        .replacingOccurrences(of: #"(?i)^(gemini|claude and gpt)\s+models$"#, with: "$1", options: .regularExpression)
      for bucket in group["buckets"]?.array ?? [] {
        guard let id = bucket["id"]?.string, let fraction = bucket["remaining_fraction"]?.double, fraction.isFinite else { continue }
        let minutes: Int? = switch bucket["window"]?.string { case "5h": 5 * 60; case "weekly": 7 * 24 * 60; default: nil }
        let family = !groupName.isEmpty ? groupName
          : id.hasPrefix("gemini-") ? "Gemini" : id.hasPrefix("3p-") ? "Claude and GPT" : "Antigravity"
        let length = minutes.map { windowLabel(minutes: $0) } ?? (bucket["name"]?.string ?? "Quota")
        // An untouched bucket reports the Unix epoch: its window has not started.
        let resetsAt = bucket["reset_time"]?.string.flatMap { isoDate($0) }.flatMap { $0.timeIntervalSince1970 > 0 ? $0 : nil }
        windows.append(UsageLimit.Window(id: id, label: "\(family) · \(length)", usedPercent: clamp((1 - fraction) * 100),
                                         windowMinutes: minutes, resetsAt: resetsAt))
      }
    }
    guard !windows.isEmpty else { return nil }
    return UsageLimit(provider: "antigravity", account: account, accountLabel: label, windows: windows)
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
