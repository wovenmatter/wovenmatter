import Foundation

// Usage and dictation history: both synced, so any server answers for
// every machine from its own library. Usage covers every
// harness on every machine, inside Woven Matter or not: each server reads its
// own machine's harness histories into the library.

/// Tokens and cost summed by the server.
public struct UsageAmounts: Codable, Sendable, Hashable {
  public var input: Int64
  public var output: Int64
  public var cacheRead: Int64
  public var cacheWrite: Int64
  /// In US dollars, as the harness reported it; 0 when it reported none.
  public var cost: Double
  /// How many model responses (or, for Pi Durable, turns) the records are.
  public var requests: Int

  public init(input: Int64 = 0, output: Int64 = 0, cacheRead: Int64 = 0, cacheWrite: Int64 = 0, cost: Double = 0, requests: Int = 0) {
    self.input = input
    self.output = output
    self.cacheRead = cacheRead
    self.cacheWrite = cacheWrite
    self.cost = cost
    self.requests = requests
  }
}

/// Usage of one session with one model in one period, on one machine.
public struct UsageGroup: Codable, Sendable, Hashable {
  /// The start of the period the group falls in.
  public var period: Date
  /// The newest record in the group.
  public var latest: Date
  public var machineID: String
  /// The Woven Matter session, when the usage was one.
  public var sessionID: String?
  /// The harness's own session identifier, for usage read from its history.
  public var nativeSessionID: String?
  /// Whether the usage was made inside Woven Matter.
  public var inWoven: Bool
  public var runtime: RuntimeKind
  public var model: String
  public var amounts: UsageAmounts

  public init(period: Date, latest: Date, machineID: String, sessionID: String?, nativeSessionID: String?, inWoven: Bool,
              runtime: RuntimeKind, model: String, amounts: UsageAmounts) {
    self.period = period
    self.latest = latest
    self.machineID = machineID
    self.sessionID = sessionID
    self.nativeSessionID = nativeSessionID
    self.inWoven = inWoven
    self.runtime = runtime
    self.model = model
    self.amounts = amounts
  }
}

/// Usage in a range, from every machine's records in this library.
public struct UsageReport: Codable, Sendable, Hashable {
  public var groups: [UsageGroup]
  /// Everything in the range.
  public var totals: UsageAmounts
  /// Distinct sessions in the range, Woven Matter's and the harnesses' own.
  public var sessions: Int
  /// Each machine's newest record of all, by machine ID, so a machine whose
  /// usage has not arrived is not read as idle.
  public var newestByMachine: [String: Date]

  public init(groups: [UsageGroup], totals: UsageAmounts, sessions: Int, newestByMachine: [String: Date]) {
    self.groups = groups
    self.totals = totals
    self.sessions = sessions
    self.newestByMachine = newestByMachine
  }
}

/// Usage recorded from `start` up to `end`, summed per session, model and
/// period of `periodSeconds`.
public struct ReadUsage: Request {
  public static let method = "usage.read"
  public typealias Reply = UsageReport
  public var start: Date
  public var end: Date
  public var periodSeconds: Int
  /// A time zone identifier ("Europe/Paris"). With a period of a day, the
  /// periods are that zone's calendar days rather than UTC days.
  public var timeZone: String?

  public init(start: Date, end: Date, periodSeconds: Int, timeZone: String? = nil) {
    self.start = start
    self.end = end
    self.periodSeconds = periodSeconds
    self.timeZone = timeZone
  }
}

/// A provider account's limits as the provider reports them now: only the
/// windows its plan has, so a plan without a five-hour window has none.
public struct UsageLimit: Codable, Sendable, Hashable {
  public struct Window: Codable, Sendable, Hashable {
    /// Names the window within its account, the same on every reading.
    public var id: String
    public var label: String
    public var usedPercent: Double
    public var windowMinutes: Int?
    public var resetsAt: Date?

    public init(id: String, label: String, usedPercent: Double, windowMinutes: Int?, resetsAt: Date?) {
      self.id = id
      self.label = label
      self.usedPercent = usedPercent
      self.windowMinutes = windowMinutes
      self.resetsAt = resetsAt
    }
  }

  /// "codex" (a ChatGPT account), "claude", "grok", "opencode-go", "openrouter" or "antigravity".
  public var provider: String
  /// Who the account is, worked out the same way on every machine, so one
  /// account signed in on two machines is one account. Empty when it is not
  /// known: such a reading is that machine's alone. One that starts with "/"
  /// lacks its first part (a ChatGPT workspace), and is the one account of
  /// its provider that ends the same way, when only one is known.
  public var account: String
  /// The account's email, or its name when it has none.
  public var accountLabel: String
  /// The plan, as the provider names it ("ChatGPT Pro", "Claude Max").
  public var plan: String?
  public var windows: [Window]
  /// A spending cap in US dollars, for an account (an API key) that has one.
  public struct Cap: Codable, Sendable, Hashable {
    public var limit: Double
    public var remaining: Double
    /// "daily", "weekly" or "monthly" when the cap starts again each period.
    public var period: String?

    public init(limit: Double, remaining: Double, period: String?) {
      self.limit = limit
      self.remaining = remaining
      self.period = period
    }
  }

  /// US dollars spent in a period the provider names ("Spent today").
  public struct Spend: Codable, Sendable, Hashable {
    public var label: String
    public var dollars: Double

    public init(label: String, dollars: Double) {
      self.label = label
      self.dollars = dollars
    }
  }

  public var cap: Cap?
  public var spending: [Spend]
  public var checkedAt: Date
  /// Why the limits could not be read, when they could not.
  public var error: String?

  public init(provider: String, account: String, accountLabel: String, plan: String? = nil, windows: [Window] = [],
              cap: Cap? = nil, spending: [Spend] = [], checkedAt: Date = Date(), error: String? = nil) {
    self.provider = provider
    self.account = account
    self.accountLabel = accountLabel
    self.plan = plan
    self.windows = windows
    self.cap = cap
    self.spending = spending
    self.checkedAt = checkedAt
    self.error = error
  }

  /// One account read on one or more machines.
  public struct Merged: Sendable, Hashable {
    public var limit: UsageLimit
    /// The machines it is signed in on, in the order they were given.
    public var machineIDs: [String]
  }

  /// Every machine's readings as one list of accounts: an account read on
  /// several machines is shown once, from its newest reading that succeeded
  /// (its newest failure when none did). A reading that does not know its
  /// account stays its machine's own. A failure that does not know its
  /// account names no one signed in, so it is no account and is left out.
  public static func merged(_ readings: [(machineID: String, limits: [UsageLimit])]) -> [Merged] {
    var order: [String] = []
    var accounts: [String: Merged] = [:]
    let whole = Set(readings.flatMap(\.limits).filter { !$0.account.isEmpty && !$0.account.hasPrefix("/") }
      .map { $0.provider + "\n" + $0.account })
    func account(_ limit: UsageLimit) -> String {
      guard limit.account.hasPrefix("/") else { return limit.account }
      let matches = whole.filter { $0.hasPrefix(limit.provider + "\n") && $0.hasSuffix(limit.account) }
      return matches.count == 1 ? String(matches.first!.dropFirst(limit.provider.count + 1)) : limit.account
    }
    for (machineID, limits) in readings {
      for limit in limits where !(limit.account.isEmpty && limit.error != nil) {
        let key = limit.provider + "\n" + (limit.account.isEmpty ? "machine:" + machineID + "\n" + limit.accountLabel : account(limit))
        guard var merged = accounts[key] else {
          order.append(key)
          accounts[key] = Merged(limit: limit, machineIDs: [machineID])
          continue
        }
        if !merged.machineIDs.contains(machineID) { merged.machineIDs.append(machineID) }
        let current = merged.limit
        let better = (current.error != nil) != (limit.error != nil) ? limit.error == nil : limit.checkedAt > current.checkedAt
        if better { merged.limit = limit }
        accounts[key] = merged
      }
    }
    return order.compactMap { accounts[$0] }
  }
}

/// The limits of the accounts this machine is signed in to, in Woven Matter
/// and in the harnesses' own sign-ins. Live state of the machine asked;
/// nothing is stored. The Usage page asks every machine it reaches.
public struct ReadUsageLimits: Request {
  public static let method = "usage.limits"
  public typealias Reply = [UsageLimit]
  public init() {}
}

/// US dollars per token for one model at public API list prices.
public struct ModelPrice: Codable, Sendable, Hashable {
  public var input: Double
  public var output: Double
  public var cacheRead: Double
  public var cacheWrite: Double

  public init(input: Double, output: Double, cacheRead: Double, cacheWrite: Double) {
    self.input = input
    self.output = output
    self.cacheRead = cacheRead
    self.cacheWrite = cacheWrite
  }
}

public struct ModelPrices: Codable, Sendable, Hashable {
  /// By lowercased model identifier.
  public var prices: [String: ModelPrice]
  public var fetchedAt: Date

  public init(prices: [String: ModelPrice], fetchedAt: Date) {
    self.prices = prices
    self.fetchedAt = fetchedAt
  }
}

/// The public list-price table, which the server downloads and keeps for a day.
public struct ReadModelPrices: Request {
  public static let method = "usage.prices"
  public typealias Reply = ModelPrices
  /// Downloads it again now.
  public var refresh: Bool
  public init(refresh: Bool = false) { self.refresh = refresh }
}

// MARK: Dictation

/// One completed dictation.
public struct Dictation: Codable, Sendable, Hashable, Identifiable {
  public var id: String
  public var machineID: String
  public var text: String
  public var recordedAt: Date

  public init(id: String, machineID: String, text: String, recordedAt: Date) {
    self.id = id
    self.machineID = machineID
    self.text = text
    self.recordedAt = recordedAt
  }
}

/// Saves a completed dictation. Saving the same `id` again changes nothing.
public struct SaveDictation: Request {
  public static let method = "dictation.save"
  public typealias Reply = Done
  public var id: String
  public var text: String
  public var recordedAt: Date

  public init(id: String, text: String, recordedAt: Date) {
    self.id = id
    self.text = text
    self.recordedAt = recordedAt
  }
}

/// Dictations from every machine, newest first.
public struct ListDictations: Request {
  public static let method = "dictation.list"
  public typealias Reply = [Dictation]
  public var limit: Int
  public var offset: Int

  public init(limit: Int, offset: Int) {
    self.limit = limit
    self.offset = offset
  }
}
