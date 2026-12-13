import Foundation
import Testing
import WovenLibrary
import WovenProtocol
@testable import WovenServerKit

// Plan limits as each provider reports them, read the way the Usage page
// shows them, and one account signed in on several machines shown once.
// The replies are shaped like the providers' own; nothing calls a provider.

private func json(_ text: String) throws -> JSONValue {
  try Wire.decoder.decode(JSONValue.self, from: Data(text.utf8))
}

private let now = Date(timeIntervalSince1970: 1_797_000_000)

@Test func anAccountSignedInOnSeveralMachinesIsOneFromItsNewestGoodReading() {
  let older = UsageLimit(provider: "codex", account: "acct/a@example.com", accountLabel: "a@example.com", plan: "ChatGPT Pro",
                         windows: [.init(id: "primary", label: "Weekly", usedPercent: 5, windowMinutes: 10080, resetsAt: nil)],
                         checkedAt: now)
  let newer = UsageLimit(provider: "codex", account: "acct/a@example.com", accountLabel: "a@example.com", plan: "ChatGPT Pro",
                         windows: [.init(id: "primary", label: "Weekly", usedPercent: 9, windowMinutes: 10080, resetsAt: nil)],
                         checkedAt: now.addingTimeInterval(30))
  let failed = UsageLimit(provider: "codex", account: "acct/a@example.com", accountLabel: "a@example.com",
                          checkedAt: now.addingTimeInterval(60), error: "Codex did not answer.")
  let other = UsageLimit(provider: "codex", account: "acct/b@example.com", accountLabel: "b@example.com", checkedAt: now)
  let unknown = UsageLimit(provider: "codex", account: "", accountLabel: "ChatGPT", checkedAt: now)
  let unknownFailure = UsageLimit(provider: "codex", account: "", accountLabel: "ChatGPT", checkedAt: now, error: "Codex did not answer.")

  let merged = UsageLimit.merged([(machineID: "mini", limits: [older, other, unknown]),
                                  (machineID: "air", limits: [newer, unknown, unknownFailure]),
                                  (machineID: "server", limits: [failed, unknownFailure])])
  // The same account on three machines is one, from its newest reading that succeeded.
  #expect(merged.count == 4)
  #expect(merged[0].limit == newer)
  #expect(merged[0].machineIDs == ["mini", "air", "server"])
  // Another account of the same provider is its own.
  #expect(merged[1].limit == other && merged[1].machineIDs == ["mini"])
  // A reading that does not know its account stays its machine's own.
  #expect(merged[2].machineIDs == ["mini"] && merged[3].machineIDs == ["air"])
  // A failure that does not know its account names no one signed in, so it is no account.
  #expect(!merged.contains { $0.limit.error != nil && $0.limit.account.isEmpty })

  // With no reading that succeeded, the newest failure stands.
  let onlyFailures = UsageLimit.merged([(machineID: "a", limits: [failed]),
                                        (machineID: "b", limits: [UsageLimit(provider: "codex", account: "acct/a@example.com",
                                                                             accountLabel: "a@example.com", checkedAt: now, error: "older")])])
  #expect(onlyFailures.count == 1 && onlyFailures[0].limit.error == "Codex did not answer.")
}

@Test func codexShowsOnlyThePlansWindows() throws {
  // Pro: one weekly window, as Codex's app server reports it (`account/rateLimits/read`).
  let pro = try json("""
    {"accountId": "acct", "rateLimits": {"limitId": "codex", "planType": "pro",
      "primary": {"usedPercent": 7, "windowDurationMins": 10080, "resetsAt": 1797655942}, "secondary": null},
     "rateLimitsByLimitId": {"codex": {"limitId": "codex", "planType": "pro",
      "primary": {"usedPercent": 7, "windowDurationMins": 10080, "resetsAt": 1797655942}, "secondary": null}}}
    """)
  let fromCLI = ProviderLimits.codex(appServer: pro, email: "A@example.com", plan: "pro", now: now)
  #expect(fromCLI.provider == "codex" && fromCLI.plan == "ChatGPT Pro" && fromCLI.accountLabel == "A@example.com")
  #expect(fromCLI.windows == [.init(id: "primary", label: "Weekly", usedPercent: 7, windowMinutes: 10080,
                                    resetsAt: Date(timeIntervalSince1970: 1797655942))])

  // Plus: five hours and a week.
  let plus = try json("""
    {"rateLimits": {"planType": "plus", "primary": {"usedPercent": 40, "windowDurationMins": 300, "resetsAt": 1797000100},
                    "secondary": {"usedPercent": 12.5, "windowDurationMins": 10080, "resetsAt": 1797500000}}}
    """)
  let plusLimit = ProviderLimits.codex(appServer: plus, email: "b@example.com", plan: "plus", now: now)
  #expect(plusLimit.plan == "ChatGPT Plus")
  #expect(plusLimit.windows.map(\.label) == ["5-hour", "Weekly"])
  #expect(plusLimit.windows.map(\.usedPercent) == [40, 12.5])

  // A window without a length: a paid plan's first is five hours, a free plan's a month.
  #expect(ProviderLimits.codexWindows(primary: .init(usedPercent: 1), secondary: nil, planType: "plus").first?.label == "5-hour")
  #expect(ProviderLimits.codexWindows(primary: .init(usedPercent: 1), secondary: nil, planType: "free").first?.label == "Monthly")

  // A model's own limit never stands for the main allowance.
  let modelOnly = try json("""
    {"rateLimits": {"limitId": "codex_bengalfox", "planType": "pro", "primary": {"usedPercent": 90, "windowDurationMins": 300}}}
    """)
  #expect(ProviderLimits.codex(appServer: modelOnly, email: "c@example.com", plan: "pro", now: now).windows.isEmpty)
}

@Test func claudeShowsTheWeekAndAModelsOwnAllowanceWithoutAFiveHourWindowItLacks() throws {
  // A plan with no five-hour window, and Fable's own weekly allowance, as Claude Code's SDK reports them.
  let ultra = try json("""
    {"email": "A@example.com", "organization": "org", "plan": "Claude Ultra", "rateLimits": {
      "five_hour": null,
      "seven_day": {"utilization": 53, "resets_at": "2026-12-17T07:00:00.419071+00:00"},
      "seven_day_opus": null, "seven_day_sonnet": null,
      "model_scoped": [{"display_name": "Fable", "utilization": 68, "resets_at": "2026-12-17T07:00:00.419222+00:00"}],
      "extra_usage": {"is_enabled": false, "monthly_limit": 20000, "used_credits": 0, "utilization": 0}}}
    """)
  let limit = try #require(ProviderLimits.claude(ultra))
  #expect(limit.provider == "claude" && limit.plan == "Claude Ultra" && limit.account == "a@example.com/org")
  #expect(limit.windows.map(\.label) == ["Weekly", "Weekly · Fable"])
  #expect(limit.windows.map(\.usedPercent) == [53, 68])
  let reset = try #require(limit.windows.first?.resetsAt)
  #expect(abs(reset.timeIntervalSince1970 - 1_797_490_800.419071) < 0.001)

  // A plan with five hours, and extra usage turned on.
  let pro = try json("""
    {"email": "b@example.com", "organization": null, "plan": "pro", "rateLimits": {
      "five_hour": {"utilization": 20, "resets_at": "2026-12-14T03:00:00Z"},
      "seven_day": {"utilization": 10, "resets_at": "2026-12-17T07:00:00Z"},
      "extra_usage": {"is_enabled": true, "monthly_limit": 5000, "used_credits": 1250, "utilization": 25}}}
    """)
  let proLimit = try #require(ProviderLimits.claude(pro))
  #expect(proLimit.plan == "Claude Pro")
  #expect(proLimit.windows.map(\.label) == ["5-hour", "Weekly", "Monthly extra usage"])
  #expect(proLimit.windows.last?.usedPercent == 25)

  // Signed in some other way than a subscription: no limits to show.
  #expect(ProviderLimits.claude(try json(#"{"email": "c@example.com", "rateLimits": null}"#)) == nil)
  // A failed read keeps the account it was for.
  let failed = try #require(ProviderLimits.claude(try json(#"{"email": "c@example.com", "error": "Claude Code did not answer."}"#)))
  #expect(failed.error == "Claude Code did not answer." && failed.account == "c@example.com/")
}

@Test func grokShowsItsPlansPeriodAndWhoIsSignedIn() throws {
  // Grok leaves an unused period's percentage out of its reply.
  let billing = try json("""
    {"config": {"currentPeriod": {"type": "USAGE_PERIOD_TYPE_WEEKLY", "start": "2026-12-10T16:29:28.516087+00:00",
                                  "end": "2026-12-17T16:29:28.516087+00:00"},
                "onDemandCap": {"val": 0}, "prepaidBalance": {"val": 0}, "isUnifiedBillingUser": true},
     "subscription_tier": "SuperGrok"}
    """)
  let account = ProviderLimits.GrokAccount(id: "user/team", label: "a@example.com")
  let unused = ProviderLimits.grok(billing: billing, account: account, now: now)
  #expect(unused.plan == "SuperGrok" && unused.account == "user/team")
  #expect(unused.windows.map(\.label) == ["Weekly"] && unused.windows.first?.usedPercent == 0)
  #expect(unused.windows.first?.windowMinutes == 7 * 24 * 60)

  let used = try json("""
    {"config": {"creditUsagePercent": 37.5, "currentPeriod": {"type": "USAGE_PERIOD_TYPE_MONTHLY",
      "start": "2026-12-01T00:00:00Z", "end": "2027-01-01T00:00:00Z"}}, "subscription_tier": "SuperGrok Heavy"}
    """)
  #expect(ProviderLimits.grok(billing: used, account: account, now: now).windows.map(\.usedPercent) == [37.5])
  #expect(ProviderLimits.grok(billing: used, account: account, now: now).windows.map(\.label) == ["Monthly"])

  // A reply without a period shows no window rather than a full allowance.
  #expect(ProviderLimits.grok(billing: try json(#"{"subscription_tier": "SuperGrok"}"#), account: account, now: now).windows.isEmpty)

  // Who is signed in comes from Grok's sign-in file, never its token.
  let file = try json("""
    {"https://auth.x.ai::client": {"key": "secret", "user_id": "user", "team_id": "team", "email": "a@example.com"}}
    """)
  #expect(ProviderLimits.grokAccount(file) == account)
  #expect(ProviderLimits.grokAccount(try json("{}")) == nil)
}

@Test func openCodeGoShowsItsThreeWindowsAndFindsOpenCodesOwnKeys() async throws {
  let usage = try json("""
    {"usage": {"rolling": {"status": "ok", "percent": 0, "resetsAt": "2026-12-14T03:33:46.278Z"},
               "weekly": {"status": "ok", "percent": 4, "resetsAt": "2026-12-14T00:00:00.000Z"},
               "monthly": {"status": "ok", "percent": 6, "resetsAt": "2026-12-21T03:21:09.000Z"}}}
    """)
  let limit = ProviderLimits.openCodeGo(usage: usage, account: ProviderLimits.keyAccount("opencode-go", "key"), now: now)
  #expect(limit.windows.map(\.label) == ["5-hour", "Weekly", "Monthly"])
  #expect(limit.windows.map(\.usedPercent) == [0, 4, 6])
  // A key names the same account on every machine without the key in it.
  #expect(limit.account == ProviderLimits.keyAccount("opencode-go", "key") && !limit.account.contains("key\u{0}"))
  #expect(ProviderLimits.keyAccount("opencode-go", "key") != ProviderLimits.keyAccount("opencode-go", "other"))

  // OpenCode's own keys: its database's, then an older release's auth.json. A self-hosted server's key is not one.
  let folder = FileManager.default.temporaryDirectory.appendingPathComponent("woven-limits-\(UUID().uuidString)")
  let openCode = folder.appendingPathComponent("opencode")
  try FileManager.default.createDirectory(at: openCode, withIntermediateDirectories: true)
  defer { try? FileManager.default.removeItem(at: folder) }
  try DatabaseFile.create(at: openCode.appendingPathComponent("opencode.db"))
  let database = try DatabaseFile(url: openCode.appendingPathComponent("opencode.db"), isCopy: false)
  _ = try database.execute("""
    CREATE TABLE credential (id TEXT, integration_id TEXT, value TEXT, active INTEGER, time_created INTEGER);
    INSERT INTO credential VALUES ('1', 'opencode-go', '{"type":"key","key":"go-key"}', 1, 2);
    INSERT INTO credential VALUES ('2', 'opencode', '{"type":"key","key":"zen-key"}', 1, 1);
    INSERT INTO credential VALUES ('3', 'opencode-go', '{"type":"key","key":"self-hosted","metadata":{"server":"https://example.com"}}', 1, 3);
    INSERT INTO credential VALUES ('4', 'opencode-go', '{"type":"key","key":"retired"}', 0, 4);
    """)
  try Data(#"{"opencode-go": {"type": "api", "key": "old-key"}}"#.utf8).write(to: openCode.appendingPathComponent("auth.json"))
  let library = try await Library.open(folder: folder.appendingPathComponent("library"), machineName: "test")
  let secrets = try await Secrets.open(library: library, store: FileSecretStore(file: folder.appendingPathComponent("secrets.json")))
  var limits = ProviderLimits(secrets: secrets, pi: nil, scratch: folder.appendingPathComponent("scratch"))
  limits.environment = ["XDG_DATA_HOME": folder.path]
  #expect(limits.openCodeKeys() == ["go-key", "zen-key", "old-key"])
}

@Test func windowsAreNamedByTheirLength() {
  #expect(ProviderLimits.windowLabel(minutes: 300) == "5-hour")
  #expect(ProviderLimits.windowLabel(minutes: 24 * 60) == "Daily")
  #expect(ProviderLimits.windowLabel(minutes: 7 * 24 * 60) == "Weekly")
  #expect(ProviderLimits.windowLabel(minutes: 30 * 24 * 60) == "Monthly")
  #expect(ProviderLimits.isoDate("2026-12-17T07:00:00Z") == Date(timeIntervalSince1970: 1_797_490_800))
  #expect(ProviderLimits.isoDate("not a date") == nil)
}

@Test func aMachineWithoutTheSignInAddsNoAccount() {
  // Claude Code signed in on one machine and not installed on another: one Claude.
  let claude = UsageLimit(provider: "claude", account: "a@example.com/org", accountLabel: "a@example.com", plan: "Claude Max",
                          windows: [.init(id: "seven_day", label: "Weekly", usedPercent: 40, windowMinutes: 10080, resetsAt: nil)],
                          checkedAt: now)
  let notInstalled = UsageLimit(provider: "claude", account: "", accountLabel: "Claude", checkedAt: now,
                                error: "Claude Code process exited with code 1.")
  let merged = UsageLimit.merged([(machineID: "air", limits: [claude]), (machineID: "server", limits: [notInstalled])])
  #expect(merged.count == 1 && merged[0].limit == claude && merged[0].machineIDs == ["air"])
  // Signed in nowhere, it is no account either.
  #expect(UsageLimit.merged([(machineID: "server", limits: [notInstalled])]).isEmpty)
  // A key the provider refuses is signed out, not an account that needs attention.
  #expect(ProviderLimits.ProviderRefusal(status: 401).signedOut && ProviderLimits.ProviderRefusal(status: 403).signedOut)
  #expect(!ProviderLimits.ProviderRefusal(status: 500).signedOut)
}

@Test func aReadingWithoutItsWorkspaceJoinsThePersonsOneAccount() {
  let full = UsageLimit(provider: "codex", account: "acct/a@example.com", accountLabel: "a@example.com", checkedAt: now)
  let partial = UsageLimit(provider: "codex", account: "/a@example.com", accountLabel: "a@example.com",
                           checkedAt: now, error: "Codex did not report its limits.")
  let joined = UsageLimit.merged([(machineID: "mini", limits: [full]), (machineID: "air", limits: [partial])])
  #expect(joined.count == 1 && joined[0].limit == full && joined[0].machineIDs == ["mini", "air"])

  // With two workspaces for the person it cannot say which, so it stays apart.
  let team = UsageLimit(provider: "codex", account: "team/a@example.com", accountLabel: "a@example.com", checkedAt: now)
  #expect(UsageLimit.merged([(machineID: "mini", limits: [full, team]), (machineID: "air", limits: [partial])]).count == 3)
  // Without the person, nothing is known: the reading is its machine's own.
  #expect(ProviderLimits.codexAccount(accountID: "acct", email: nil) == "")
  #expect(ProviderLimits.codexAccount(accountID: nil, email: "A@example.com") == "/a@example.com")
}

@Test func anOpenRouterKeyShowsItsOwnCapAndSpendOnly() throws {
  let account = ProviderLimits.keyAccount("openrouter", "key")
  let capped = ProviderLimits.openRouter(key: try json("""
    {"label": "sk-or-v1-abc...xyz", "limit": 20, "limit_remaining": 12.5, "limit_reset": "monthly", "usage": 41.2,
     "usage_daily": 0.4, "usage_weekly": 3, "usage_monthly": 7.5, "is_free_tier": false}
    """), account: account)
  // A monthly cap counts what is left of it this month, not everything the key ever spent.
  #expect(capped.cap == UsageLimit.Cap(limit: 20, remaining: 12.5, period: "monthly"))
  #expect(capped.spending.map(\.label) == ["Spent today", "Spent this week", "Spent this month", "Spent in all"])
  #expect(capped.spending.map(\.dollars) == [0.4, 3, 7.5, 41.2])
  #expect(capped.accountLabel == "sk-or-v1-abc...xyz" && capped.plan == nil && capped.windows.isEmpty)

  // A key with no cap shows only what it spent.
  let uncapped = ProviderLimits.openRouter(key: try json("""
    {"label": "", "limit": null, "limit_remaining": null, "usage": 2, "usage_daily": 0, "is_free_tier": true}
    """), account: account)
  #expect(uncapped.cap == nil)
  #expect(uncapped.spending.map(\.dollars) == [0, 2])
  #expect(uncapped.accountLabel == "API key" && uncapped.plan == "Free tier")

  // A cap whose remainder is not reported is not shown as full.
  let unknown = ProviderLimits.openRouter(key: try json(#"{"limit": 20, "usage": 41.2}"#), account: account)
  #expect(unknown.cap == nil && unknown.spending.map(\.dollars) == [41.2])
}

@Test func antigravityShowsGeminiAndTheOtherModelsApart() async throws {
  let output = """
    {"conversation_id": "", "status": "SUCCESS", "response": "", "command": {"name": "usage", "data": {"groups": [
      {"name": "Gemini Models", "buckets": [
        {"id": "gemini-weekly", "name": "Weekly Limit Remaining", "window": "weekly", "remaining_fraction": 0.25,
         "reset_time": "2026-12-08T06:54:52Z"},
        {"id": "gemini-5h", "name": "Five Hour Limit Remaining", "window": "5h", "remaining_fraction": 0,
         "reset_time": "2026-12-02T20:37:12Z"}]},
      {"name": "Claude and GPT models", "buckets": [
        {"id": "3p-5h", "name": "Five Hour Limit Remaining", "window": "5h", "remaining_fraction": 1,
         "reset_time": "1970-01-01T00:00:00Z"}]}]}}}
    """
  let limit = try #require(ProviderLimits.antigravity(usage: output, account: "google:a@x.com", label: "a@x.com"))
  #expect(limit.windows.map(\.label) == ["Gemini · Weekly", "Gemini · 5-hour", "Claude and GPT · 5-hour"])
  #expect(limit.windows.map(\.usedPercent) == [75, 100, 0])
  #expect(limit.windows.map(\.windowMinutes) == [7 * 24 * 60, 300, 300])
  // An untouched window reports the Unix epoch: it has not started, so it has no reset.
  #expect(limit.windows[2].resetsAt == nil && limit.windows[0].resetsAt != nil)
  #expect(ProviderLimits.antigravity(usage: #"{"status":"SUCCESS","command":{"name":"usage","data":{}}}"#,
                                     account: "", label: "Antigravity") == nil)
  #expect(ProviderLimits.antigravity(usage: "Please sign in", account: "", label: "Antigravity") == nil)

  // Who it is signed in as, from the CLI's token file when it keeps one.
  let folder = FileManager.default.temporaryDirectory.appendingPathComponent("woven-limits-\(UUID().uuidString)")
  defer { try? FileManager.default.removeItem(at: folder) }
  let tokens = folder.appendingPathComponent(".gemini/antigravity-cli")
  try FileManager.default.createDirectory(at: tokens, withIntermediateDirectories: true)
  let library = try await Library.open(folder: folder.appendingPathComponent("library"), machineName: "test")
  let secrets = try await Secrets.open(library: library, store: FileSecretStore(file: folder.appendingPathComponent("secrets.json")))
  var limits = ProviderLimits(secrets: secrets, pi: nil, scratch: folder.appendingPathComponent("scratch"))
  limits.home = folder
  #expect(limits.antigravityEmail() == nil)
  try Data(#"{"token": {"access_token": "a"}, "id_token_email": " person@x.com "}"#.utf8)
    .write(to: tokens.appendingPathComponent("antigravity-oauth-token"))
  #expect(limits.antigravityEmail() == "person@x.com")
}
