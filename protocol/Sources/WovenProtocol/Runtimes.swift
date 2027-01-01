import Foundation

// The runtimes on one machine and the sign-ins they use. Each request is
// answered by the server of the machine asked, about that machine only.

/// One runtime on the machine asked.
public struct RuntimeStatus: Codable, Sendable, Hashable {
  public var runtime: RuntimeKind
  public var name: String
  /// Its CLI or SDK is here.
  public var installed: Bool
  /// Whether its ACP adapter, which ships with the server, is here; nil for a runtime without one.
  public var adapterInstalled: Bool?
  /// The adapter's version number.
  public var adapterVersion: String?
  /// The server is installing its adapter now. Adapters ship with the server, so this is always
  /// false; the released apps that read it need it there.
  public var installingAdapter: Bool
  /// The CLI's or SDK's version number, as it reports it.
  public var version: String?
  /// Whether the CLI reports a sign-in; nil when the runtime has no sign-in
  /// of its own (Pi Durable's are listed by `ListSignIns`) or it could not tell.
  public var signedIn: Bool?
  /// The accounts the CLI reports, when it names them.
  public var accounts: [RuntimeAccount]
  /// What is missing or what went wrong, for people.
  public var detail: String?
  /// The newest release, when the request asked for it and it could be found.
  public var latestVersion: String?
  /// The server had to fall back to a previous status or had no answer at all.
  public var statusTimedOut: Bool?
  /// Whose the CLI is and how it is updated. Nil for a runtime that comes with
  /// Woven Matter, without the CLI, and from a server that does not say.
  public var installation: RuntimeInstallation?
  /// The installed CLI lacks something Woven Matter runs it through, in words
  /// for people. Nil when it has it or could not be asked.
  public var incompatible: String?
  /// The server does what `InstallRuntime.intent` says and no more. Nil from
  /// one of an earlier release, which updates a CLI that is there whatever is
  /// asked, and whichever it is: ask it for neither (`request`).
  public var followsIntent: Bool?

  public init(runtime: RuntimeKind, name: String, installed: Bool, adapterInstalled: Bool? = nil,
              adapterVersion: String? = nil, installingAdapter: Bool = false, version: String? = nil, signedIn: Bool? = nil,
              accounts: [RuntimeAccount] = [], detail: String? = nil, latestVersion: String? = nil) {
    self.runtime = runtime
    self.name = name
    self.installed = installed
    self.adapterInstalled = adapterInstalled
    self.adapterVersion = adapterVersion
    self.installingAdapter = installingAdapter
    self.version = version
    self.signedIn = signedIn
    self.accounts = accounts
    self.detail = detail
    self.latestVersion = latestVersion
  }

  /// A session can start with it: the CLI and, where it has one, the adapter are here.
  public var isReady: Bool { installed && adapterInstalled != false }

  /// What asks this machine's server to install this CLI, or to update the
  /// installation this names. Nil when the server has not said that it can do just that.
  public func request(_ intent: InstallRuntime.Intent) -> InstallRuntime? {
    guard followsIntent == true else { return nil }
    guard intent == .update else { return InstallRuntime(runtime: runtime, intent: intent) }
    guard installed, let installation, installation.canUpdate else { return nil }
    return InstallRuntime(runtime: runtime, intent: intent, installation: installation.identity)
  }
}

/// The person's own installation of a harness CLI: the one this machine's
/// sessions run, by its path, and what may update it.
public struct RuntimeInstallation: Codable, Sendable, Hashable {
  public struct Owner: RawRepresentable, Codable, Sendable, Hashable {
    public var rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }
    public init(from decoder: any Decoder) throws { rawValue = try decoder.singleValueContainer().decode(String.self) }
    public func encode(to encoder: any Encoder) throws {
      var container = encoder.singleValueContainer()
      try container.encode(rawValue)
    }

    /// The vendor's own installer, whose updater updates it.
    public static let vendor = Owner(rawValue: "vendor")
    public static let homebrew = Owner(rawValue: "homebrew")
    public static let npm = Owner(rawValue: "npm")
    /// Something else, or nothing that could be proven.
    public static let unknown = Owner(rawValue: "unknown")
  }

  public var owner: Owner
  /// The command as it is found, before any link is followed.
  public var path: String
  /// The Homebrew cask or formula, or npm package, that owns it.
  public var package: String?
  /// The folder an update of it changes. Nil when its owner is unknown.
  public var root: String?
  /// Where its new releases come from: the channel its settings follow, its
  /// npm tag or its Homebrew tap. Nil when that is not known.
  public var channel: String?
  /// `InstallRuntime` can update it. Otherwise `guidance` says what to do.
  public var canUpdate: Bool
  /// The command that updates it, for people.
  public var command: String?
  /// Why Woven Matter leaves it alone and how to update it by hand.
  public var guidance: String?
  /// Other installations of the same command on this machine, which sessions do not run.
  public var others: [String]

  /// What makes it this installation and no other. A release looked up for
  /// one, and an update asked for one, count for no other.
  public struct Identity: Codable, Sendable, Hashable {
    public var owner: Owner
    public var path: String
    public var package: String?
    public var root: String?
    public var channel: String?
  }

  public var identity: Identity { Identity(owner: owner, path: path, package: package, root: root, channel: channel) }

  public init(owner: Owner, path: String, package: String? = nil, root: String? = nil, channel: String? = nil,
              canUpdate: Bool, command: String? = nil, guidance: String? = nil, others: [String] = []) {
    self.owner = owner
    self.path = path
    self.package = package
    self.root = root
    self.channel = channel
    self.canUpdate = canUpdate
    self.command = command
    self.guidance = guidance
    self.others = others
  }
}

/// One account a harness CLI is signed in with.
public struct RuntimeAccount: Codable, Sendable, Hashable {
  /// How it signs in ("API key", "OAuth", "Claude subscription").
  public var method: String
  public var name: String?
  /// What `SignOut` names to remove this account alone (OpenCode keeps several);
  /// nil when signing out removes the CLI's one sign-in.
  public var credential: String?

  public init(method: String, name: String?, credential: String? = nil) {
    self.method = method
    self.name = name
    self.credential = credential
  }
}

extension RuntimeStatus {
  /// A newer release than the installed one is published.
  public var updateAvailable: Bool {
    guard statusTimedOut != true, installed, let version, let latestVersion else { return false }
    return Self.isNewer(latestVersion, than: version)
  }

  /// Compares version numbers part by part; text after a part's digits is
  /// ignored. With equal numbers a prerelease ("1.2.0-alpha.3") comes before
  /// its release, and two compare by their identifiers, as semantic
  /// versioning orders them.
  public static func isNewer(_ candidate: String, than current: String) -> Bool {
    func split(_ text: String) -> (numbers: [Int], prerelease: [Substring]) {
      let version = text.prefix { $0 != "+" }
      let core = version.prefix { $0 != "-" }
      return (core.split(separator: ".").map { Int($0.prefix { $0.isNumber }) ?? 0 },
              version.dropFirst(core.count + 1).split(separator: "."))
    }
    let a = split(candidate), b = split(current)
    for index in 0..<max(a.numbers.count, b.numbers.count) {
      let x = index < a.numbers.count ? a.numbers[index] : 0, y = index < b.numbers.count ? b.numbers[index] : 0
      if x != y { return x > y }
    }
    if a.prerelease.isEmpty || b.prerelease.isEmpty { return a.prerelease.isEmpty && !b.prerelease.isEmpty }
    for (x, y) in zip(a.prerelease, b.prerelease) where x != y {
      switch (Int(x), Int(y)) {
      case (let x?, let y?): if x != y { return x > y }
      case (nil, nil): return x.utf8.lexicographicallyPrecedes(y.utf8) == false
      case (let number, _): return number == nil
      }
    }
    return a.prerelease.count > b.prerelease.count
  }
}

/// Every runtime this server knows, with what is installed and signed in here.
/// `checkForUpdates` also looks up each one's newest release.
public struct ListRuntimes: Request {
  public static let method = "runtimes.list"
  public typealias Reply = [RuntimeStatus]
  public var checkForUpdates: Bool
  public init(checkForUpdates: Bool = false) { self.checkForUpdates = checkForUpdates }
}

/// The options a runtime last reported on the machine asked (its models,
/// thinking levels, permission modes and slash commands), or nil if that
/// machine has no usable local catalog.
public struct GetRuntimeConfiguration: Request {
  public static let method = "runtimes.configuration"
  public typealias Reply = SessionConfiguration?
  public var runtime: RuntimeKind
  public init(runtime: RuntimeKind) { self.runtime = runtime }
}

/// What a runtime offers, as it last reported it on any machine: the synced
/// setting `runtimeOptions.<runtime>`, which a server writes when its
/// runtime reports something it does not hold. A machine where the runtime
/// has not run offers these until it has, and a UI draws a chat's controls
/// with them before the chat's own options arrive.
public struct RuntimeOptions: Codable, Sendable, Hashable {
  public var models: [SessionOption]
  /// The levels of the model last reported, for a model whose own are not known.
  public var thinkingLevels: [SessionOption]
  /// Each model's own thinking levels, as last reported with it.
  public var modelThinkingLevels: [String: [SessionOption]]
  public var permissionModes: [SessionOption]
  /// The slash commands it last reported, for a new chat's composer before it starts.
  public var commands: [SessionCommand]

  public init(models: [SessionOption] = [], thinkingLevels: [SessionOption] = [],
              modelThinkingLevels: [String: [SessionOption]] = [:], permissionModes: [SessionOption] = [],
              commands: [SessionCommand] = []) {
    self.models = models
    self.thinkingLevels = thinkingLevels
    self.modelThinkingLevels = modelThinkingLevels
    self.permissionModes = permissionModes
    self.commands = commands
  }

  /// A field that cannot be read is empty, so one bad field never loses the rest.
  public init(from decoder: any Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    models = (try? container.decode([SessionOption].self, forKey: .models)) ?? []
    thinkingLevels = (try? container.decode([SessionOption].self, forKey: .thinkingLevels)) ?? []
    modelThinkingLevels = (try? container.decode([String: [SessionOption]].self, forKey: .modelThinkingLevels)) ?? [:]
    permissionModes = (try? container.decode([SessionOption].self, forKey: .permissionModes)) ?? []
    commands = (try? container.decode([SessionCommand].self, forKey: .commands)) ?? []
  }

  public static let settingPrefix = "runtimeOptions."
  public static func setting(_ runtime: RuntimeKind) -> String { settingPrefix + runtime.rawValue }

  /// The thinking levels `model` offers, as far as they are known.
  public func thinkingLevels(for model: String?) -> [SessionOption] {
    model.flatMap { modelThinkingLevels[$0] } ?? thinkingLevels
  }
}

/// A model, thinking level and permission mode by the runtime's own
/// identifiers, any of them missing. Two kinds of synced setting hold them:
/// a runtime's defaults for new chats, `agentDefaults.<runtime>` (every
/// machine) and `agentDefaults.<runtime>.<machineID>` (one machine), with
/// the chats' `tools` beside them; and the choices it was last used with on
/// any machine, `lastChoices.<runtime>`, which only servers write.
public struct RuntimeChoices: Codable, Sendable, Hashable {
  public var model: String?
  public var thinking: String?
  public var permission: String?

  public init(model: String? = nil, thinking: String? = nil, permission: String? = nil) {
    self.model = model
    self.thinking = thinking
    self.permission = permission
  }

  /// Read from a setting's value, which may hold other fields too.
  public init(_ value: JSONValue?) {
    self.init(model: value?["model"]?.string, thinking: value?["thinking"]?.string,
              permission: value?["permission"]?.string)
  }

  /// The value a setting holds: the fields that are set.
  public var json: JSONValue {
    var fields: [String: JSONValue] = [:]
    if let model { fields["model"] = .string(model) }
    if let thinking { fields["thinking"] = .string(thinking) }
    if let permission { fields["permission"] = .string(permission) }
    return .object(fields)
  }

  public var isEmpty: Bool { model == nil && thinking == nil && permission == nil }

  public static func defaultsSetting(_ runtime: RuntimeKind, machineID: String? = nil) -> String {
    "agentDefaults.\(runtime.rawValue)" + (machineID.map { ".\($0)" } ?? "")
  }

  public static let lastUsedPrefix = "lastChoices."
  public static func lastUsedSetting(_ runtime: RuntimeKind) -> String { lastUsedPrefix + runtime.rawValue }

  /// These where set, else `other`'s, field by field.
  public func over(_ other: RuntimeChoices) -> RuntimeChoices {
    RuntimeChoices(model: model ?? other.model, thinking: thinking ?? other.thinking, permission: permission ?? other.permission)
  }

  /// What a new session with `runtime` starts with: for each field this
  /// machine's default for new chats, else the default for every machine,
  /// else what the runtime was last used with, whose thinking level comes
  /// only with its own model. A runtime that takes a level only with a
  /// model (`thinkingNeedsModel`) has none while the model is its own.
  /// `levels` gives the thinking levels known for a model, if any: a last
  /// level the model does not offer is left to the runtime.
  public static func newSession(_ runtime: RuntimeKind, machineDefaults: RuntimeChoices, defaults: RuntimeChoices,
                                last: RuntimeChoices, levels: (String) -> [SessionOption]? = { _ in nil }) -> RuntimeChoices {
    let chosen = machineDefaults.over(defaults)
    let model = chosen.model ?? last.model
    var thinking = chosen.thinking ?? (model == last.model ? last.thinking : nil)
    if model == nil, runtime.thinkingNeedsModel { thinking = nil }
    if chosen.thinking == nil, let level = thinking, let model, let known = levels(model),
       !known.contains(where: { $0.id == level }) {
      thinking = nil
    }
    return RuntimeChoices(model: model, thinking: thinking, permission: chosen.permission ?? last.permission)
  }
}

extension RuntimeKind {
  /// Its models depend on the providers and sign-ins of the machine it runs
  /// on, so a model used on another machine may not be there.
  public var modelsDependOnMachine: Bool { self == .piDurable || self == .openCode }

  /// It takes a thinking level only as part of a chosen model (OpenCode's variants).
  public var thinkingNeedsModel: Bool { self == .openCode }
}

/// Installs a runtime's CLI with its vendor's installer, or updates it with
/// what owns its installation (`RuntimeInstallation`), only ever because the
/// person asked. Replies once it is done, with the runtime's status after.
/// Refused with `busy` while anything works with the CLI on the machine. Pi
/// Durable, like the ACP adapters, comes with the server and is refused.
public struct InstallRuntime: Request {
  public static let method = "runtimes.install"
  public typealias Reply = RuntimeStatus

  /// What the person chose, so a page that is out of date never turns an
  /// install into an update of a CLI that is there by now.
  public struct Intent: RawRepresentable, Codable, Sendable, Hashable {
    public var rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }
    public init(from decoder: any Decoder) throws { rawValue = try decoder.singleValueContainer().decode(String.self) }
    public func encode(to encoder: any Encoder) throws {
      var container = encoder.singleValueContainer()
      try container.encode(rawValue)
    }

    /// Install what is missing. A CLI that is there is left as it is.
    public static let install = Intent(rawValue: "install")
    /// Update the CLI that is there. Nothing is installed in place of a missing one.
    public static let update = Intent(rawValue: "update")
  }

  public var runtime: RuntimeKind
  /// Nil from a UI that does not say. It may be out of date and mean an
  /// install, so a CLI that is there is left as it is.
  public var intent: Intent?
  /// The installation the person was shown, which an update needs: it is
  /// refused when the machine runs another one now.
  public var installation: RuntimeInstallation.Identity?

  public init(runtime: RuntimeKind, intent: Intent? = nil, installation: RuntimeInstallation.Identity? = nil) {
    self.runtime = runtime
    self.intent = intent
    self.installation = installation
  }
}

/// One way Pi Durable reaches a model provider, on the machine asked.
public struct SignIn: Codable, Sendable, Hashable {
  public enum Kind: String, Codable, Sendable, Hashable {
    /// A subscription (ChatGPT, Claude, Grok): the sign-in of the harness that
    /// owns it (Codex, Claude Code, Grok Build) on this machine.
    case subscription
    /// An API key. Synced, sealed separately for each machine.
    case apiKey
  }

  /// How a subscription that a harness owns stands on the machine asked.
  public struct State: RawRepresentable, Codable, Sendable, Hashable {
    public var rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }
    public init(from decoder: any Decoder) throws { rawValue = try decoder.singleValueContainer().decode(String.self) }
    public func encode(to encoder: any Encoder) throws {
      var container = encoder.singleValueContainer()
      try container.encode(rawValue)
    }

    /// The harness is not on that machine.
    public static let notInstalled = State(rawValue: "notInstalled")
    public static let signedOut = State(rawValue: "signedOut")
    public static let signedIn = State(rawValue: "signedIn")
    /// The harness is signed in with an API key, which is not the subscription.
    public static let apiKeyOnly = State(rawValue: "apiKeyOnly")
    /// The harness could not renew its sign-in: sign in again.
    public static let needsReconnect = State(rawValue: "needsReconnect")
    /// The harness did not say how it is signed in: ask again.
    public static let couldNotCheck = State(rawValue: "couldNotCheck")
  }

  public var provider: String
  public var name: String
  public var kind: Kind
  public var connected: Bool
  /// The signed-in account, when the provider names it (Claude Code's email).
  public var account: String?
  /// For a subscription a harness owns, how it stands there.
  public var state: State?
  /// What the person should know about `state`, such as why to sign in again.
  public var message: String?
  /// The harness whose own sign-in this subscription is (Codex, Claude Code, Grok Build).
  public var runtime: RuntimeKind?

  public init(provider: String, name: String, kind: Kind, connected: Bool, account: String? = nil,
              state: State? = nil, message: String? = nil, runtime: RuntimeKind? = nil) {
    self.provider = provider
    self.name = name
    self.kind = kind
    self.connected = connected
    self.account = account
    self.state = state
    self.message = message
    self.runtime = runtime
  }
}

public struct ListSignIns: Request {
  public static let method = "signIns.list"
  public typealias Reply = [SignIn]
  public init() {}
}

/// What a sign-in flow shows the person while it runs.
public enum SignInEvent: Codable, Sendable, Hashable {
  /// Open this address; `code` is what to enter there, when there is one.
  case open(url: String, code: String?, instructions: String?)
  /// The flow needs text from the person (`AnswerSignIn`).
  case prompt(id: String, message: String)
  case finished(SignIn)
  case failed(message: String)

  private enum Key: String, CodingKey { case type, url, code, instructions, id, message, signIn }

  public init(from decoder: any Decoder) throws {
    let container = try decoder.container(keyedBy: Key.self)
    switch try container.decode(String.self, forKey: .type) {
    case "open":
      self = .open(url: try container.decode(String.self, forKey: .url),
                   code: try container.decodeIfPresent(String.self, forKey: .code),
                   instructions: try container.decodeIfPresent(String.self, forKey: .instructions))
    case "prompt":
      self = .prompt(id: try container.decode(String.self, forKey: .id), message: try container.decode(String.self, forKey: .message))
    case "finished": self = .finished(try container.decode(SignIn.self, forKey: .signIn))
    case "failed": self = .failed(message: try container.decode(String.self, forKey: .message))
    case let other:
      throw DecodingError.dataCorruptedError(forKey: .type, in: container, debugDescription: "Unknown sign-in event \(other)")
    }
  }

  public func encode(to encoder: any Encoder) throws {
    var container = encoder.container(keyedBy: Key.self)
    switch self {
    case .open(let url, let code, let instructions):
      try container.encode("open", forKey: .type)
      try container.encode(url, forKey: .url)
      try container.encodeIfPresent(code, forKey: .code)
      try container.encodeIfPresent(instructions, forKey: .instructions)
    case .prompt(let id, let message):
      try container.encode("prompt", forKey: .type)
      try container.encode(id, forKey: .id)
      try container.encode(message, forKey: .message)
    case .finished(let signIn):
      try container.encode("finished", forKey: .type)
      try container.encode(signIn, forKey: .signIn)
    case .failed(let message):
      try container.encode("failed", forKey: .type)
      try container.encode(message, forKey: .message)
    }
  }
}

/// Runs a sign-in flow on the machine asked: a subscription's (`provider`),
/// which is the owning harness's own sign-in, or a harness CLI's own sign-in (`runtime`, with the catalog's
/// `signInMethod` and, for a key method, the `key`). The reply is the flow's
/// identifier (for `AnswerSignIn`); events follow until it finishes or fails.
/// Unsubscribing cancels it.
public struct StartSignIn: Subscription {
  public static let method = "signIns.start"
  public typealias Reply = String
  public typealias Event = SignInEvent
  public var provider: String
  public var runtime: RuntimeKind?
  public var signInMethod: String?
  public var key: String?
  public init(provider: String) { self.provider = provider }
  public init(runtime: RuntimeKind, signInMethod: String, key: String? = nil) {
    self.provider = runtime.rawValue
    self.runtime = runtime
    self.signInMethod = signInMethod
    self.key = key
  }
}

public struct AnswerSignIn: Request {
  public static let method = "signIns.answer"
  public typealias Reply = Done
  public var flowID: String
  public var promptID: String
  public var answer: String
  public init(flowID: String, promptID: String, answer: String) {
    self.flowID = flowID
    self.promptID = promptID
    self.answer = answer
  }
}

/// Sets an API key for every machine, sealed separately for each with that
/// machine's public key; nil removes it everywhere.
public struct SetAPIKey: Request {
  public static let method = "signIns.setKey"
  public typealias Reply = Done
  public var provider: String
  public var key: String?
  public init(provider: String, key: String?) {
    self.provider = provider
    self.key = key
  }
}

/// One model Pi Durable can use, from its provider's catalog.
public struct ProviderModel: Codable, Sendable, Hashable {
  /// `provider/model`, as Pi Durable's settings name it.
  public var id: String
  public var name: String
  public var provider: String
  public var providerName: String
  /// The window it runs at unless another of `contextWindows` is chosen.
  public var contextWindow: Int?
  /// The windows it can run with, when there is a choice.
  public var contextWindows: [Int]?

  public init(id: String, name: String, provider: String, providerName: String, contextWindow: Int? = nil,
              contextWindows: [Int]? = nil) {
    self.id = id
    self.name = name
    self.provider = provider
    self.providerName = providerName
    self.contextWindow = contextWindow
    self.contextWindows = contextWindows
  }
}

/// The models of every provider Pi Durable is connected to on the machine
/// asked. `refresh` fetches the providers' catalogs again first.
public struct ListProviderModels: Request {
  public static let method = "signIns.models"
  public typealias Reply = [ProviderModel]
  public var refresh: Bool
  public init(refresh: Bool = false) { self.refresh = refresh }
}

/// Signs a subscription out on the machine asked, which signs its harness out
/// there, or signs a harness CLI out there (`runtime`; `credential` removes one OpenCode account).
public struct SignOut: Request {
  public static let method = "signIns.signOut"
  public typealias Reply = Done
  public var provider: String
  public var runtime: RuntimeKind?
  public var credential: String?
  public init(provider: String) { self.provider = provider }
  public init(runtime: RuntimeKind, credential: String? = nil) {
    self.provider = runtime.rawValue
    self.runtime = runtime
    self.credential = credential
  }
}
