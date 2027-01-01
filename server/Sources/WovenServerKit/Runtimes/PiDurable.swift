import Foundation
import Synchronization
import WovenProtocol

/// Where Pi Durable's credentials come from: the server's own secrets. Set
/// once the server has opened them.
final class PiCredentialSource: Sendable {
  private let secrets = Mutex<Secrets?>(nil)

  func attach(_ secrets: Secrets) { self.secrets.withLock { $0 = secrets } }
  var current: Secrets? { secrets.withLock { $0 } }
}

/// Pi Durable: `default-agent/` run with Node as one child process per
/// session, spoken to over ACP like the other harnesses. Its SDK keeps its
/// stock SQLite storage in `pi-durable/pi-durable.sqlite` under the data
/// folder, a file of its own; it is never given the library.
public final class PiDurableRuntime: LocalModelDiscovery {
  public var kind: RuntimeKind { .piDurable }
  /// The Claude subscription: Claude Code's own sign-in on this machine, which
  /// Pi Durable runs Claude Code with. ChatGPT and Grok are Codex's and Grok
  /// Build's (`HarnessCredentials`).
  static let claude = "claude-subscription"

  let data: URL
  let credentials = PiCredentialSource()
  private let logs: URL
  /// `default-agent/`; a test gives a stand-in.
  private let agent: URL

  public init(dataFolder: URL) {
    data = dataFolder.appendingPathComponent("pi-durable", isDirectory: true)
    logs = dataFolder.appendingPathComponent("logs", isDirectory: true)
    agent = Resources.defaultAgent
  }

  init(dataFolder: URL, agent: URL) {
    data = dataFolder.appendingPathComponent("pi-durable", isDirectory: true)
    logs = dataFolder.appendingPathComponent("logs", isDirectory: true)
    self.agent = agent
  }

  private var entry: URL { agent.appendingPathComponent("src/main.mjs") }
  private var environment: [String: String] {
    ["WOVEN_PI_DATA": data.path, CLIUpdates.variable: CLIUpdates.shared.folder.path]
  }

  public func open(_ start: RuntimeStart) async throws -> any RuntimeSession {
    guard let node = Resources.node else { throw RuntimeError.failed("Pi Durable needs Node, which is not on this machine.") }
    try FileManager.default.createDirectory(at: data, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: logs, withIntermediateDirectories: true)
    let credentials = credentials
    var childEnvironment = environment
    if start.sessionID == "options" { childEnvironment["WOVEN_PI_DISCOVERY"] = "1" }
    let profile = ACPProfile(
      kind: .piDurable, executable: node, arguments: [entry.path], environment: childEnvironment,
      launchFiles: { [data, agent, entry] in
        let manifest = "node_modules/@earendil-works/pi-durable/package.json"
        return RuntimeFiles([entry.path, agent.appendingPathComponent(manifest).path,
                             data.appendingPathComponent("sdk/current/" + manifest).path])
      },
      handleRequest: { method, params in
        let secrets = credentials.current
        switch method {
        case "woven/credentials":
          return .object(["credentials": await secrets?.piCredentials(for: params["provider"]?.string) ?? .object([:])])
        case "woven/settings":
          return .object(["settings": await secrets?.piSettings() ?? .object([:])])
        default:
          throw RuntimeError.failed("Woven Matter does not offer \(method).")
        }
      },
      ownTurnsEndQuietly: true, ordersModels: true, logFile: logs.appendingPathComponent("piDurable-\(start.sessionID).log"), tools: start.tools)
    return try await ACPSession.open(profile: profile, start: start)
  }

  /// Its tables are dropped from the shared store, where each session keeps
  /// its own under a prefix made from its id.
  public func discard(_ session: any RuntimeSession) async {
    await session.stop()
    guard let node = Resources.node else { return }
    let prefix = "s" + session.nativeHandle.replacingOccurrences(of: "-", with: "").lowercased() + "_"
    let script = """
      const { DatabaseSync } = require('node:sqlite');
      const [path, prefix] = process.argv.slice(1);
      const database = new DatabaseSync(path);
      database.exec('PRAGMA busy_timeout = 10000');
      // Twice, since a full-text table's own tables go with it but cannot go before it.
      for (let pass = 0; pass < 2; pass++) {
        for (const { name } of database.prepare("SELECT name FROM sqlite_master WHERE type = 'table'").all()) {
          if (!name.startsWith(prefix)) continue;
          try { database.exec(`DROP TABLE IF EXISTS "${name.replaceAll('"', '""')}"`); } catch {}
        }
      }
      database.close();
      """
    await ChildProcess.run(node, ["-e", script, data.appendingPathComponent("pi-durable.sqlite").path, prefix], timeout: .seconds(20))
  }

  public func status() async -> RuntimeStatus {
    let name = "Pi Durable"
    guard Resources.node != nil else { return RuntimeStatus(runtime: kind, name: name, installed: false, detail: "Node is not installed.") }
    let result = try? await control(.object(["action": .string("providers")]))
    guard let version = result?["sdkVersion"]?.string else {
      return RuntimeStatus(runtime: kind, name: name, installed: false, detail: "Its SDK could not load.")
    }
    // A model server's models need no sign-in.
    let servers = (try? await credentials.current?.localModelServers()) ?? []
    // The harnesses' sign-ins as last read: a status is asked often, and their CLIs need not start for it.
    let signIns = await self.signIns(result, fresh: false)
    return RuntimeStatus(runtime: kind, name: name, installed: true, version: version,
                         signedIn: servers.isEmpty ? signIns.map { $0.contains { $0.connected } } : true)
  }

  /// Installs Pi Durable's packages when they are missing, or the latest SDK
  /// for new sessions when they are there.
  public func install() async throws {
    let modules = agent.appendingPathComponent("node_modules")
    if !FileManager.default.fileExists(atPath: modules.path) {
      guard let npm = ChildProcess.find("npm") else { throw RuntimeError.failed("Installing Pi Durable needs npm.") }
      let result = await ChildProcess.run(npm, ["ci", "--omit=dev", "--omit=optional", "--no-audit", "--no-fund"],
                                          directory: agent.path, timeout: .seconds(900))
      guard result.status == 0 else { throw RuntimeError.failed("npm ci failed: \(result.output.suffix(2000))") }
      return
    }
    _ = try await control(.object(["action": .string("update-sdk")]))
  }

  // MARK: Sign-ins

  /// Every provider Pi Durable reaches, with whether this machine is connected,
  /// asking Codex and Grok Build now.
  func signIns() async -> [SignIn]? {
    await signIns(try? await control(.object(["action": .string("providers")])), fresh: true)
  }

  private func signIns(_ response: JSONValue?, fresh: Bool) async -> [SignIn]? {
    guard let result = response,
          let providers = result["providers"]?.array else { return nil }
    let secrets = credentials.current
    // The Claude subscription is Claude Code's own sign-in on this machine. Its saved
    // marker follows what Claude Code says, and stays when Claude Code gave no answer.
    if let secrets, let signedIn = result["claudeSignedIn"]?.bool {
      let saved = ((try? await secrets.subscription(Self.claude)) ?? nil) != nil
      if signedIn != saved { try? await secrets.setSubscription(Self.claude, signedIn ? .object(["type": .string("native")]) : nil) }
    }
    let keys = (try? await secrets?.apiKeys()) ?? [:]
    // ChatGPT and Grok are asked of Codex and Grok Build, side by side.
    let harness = secrets?.harness
    async let chatGPT = fresh ? harness?.status(.chatGPT) : harness?.lastStatus(.chatGPT)
    async let grok = fresh ? harness?.status(.grok) : harness?.lastStatus(.grok)
    let harnessed: [String: HarnessCredentials.Status] = [HarnessCredentials.Provider.chatGPT.rawValue: await chatGPT ?? .notInstalled,
                                                          HarnessCredentials.Provider.grok.rawValue: await grok ?? .notInstalled]
    var list: [SignIn] = []
    for provider in providers {
      guard let id = provider["id"]?.string else { continue }
      let name = provider["name"]?.string ?? id
      if let status = harnessed[id], let owner = HarnessCredentials.Provider(rawValue: id) {
        list.append(Self.signIn(owner, name: name, status: status))
        continue
      }
      let kind: SignIn.Kind = provider["kind"]?.string == "subscription" ? .subscription : .apiKey
      let connected = kind == .apiKey ? keys[id] != nil : ((try? await secrets?.subscription(id)) ?? nil) != nil
      guard id == Self.claude else {
        list.append(SignIn(provider: id, name: name, kind: kind, connected: connected))
        continue
      }
      // Claude's account is the one Claude Code names now, never a saved copy.
      let account = connected ? result["claudeAccount"]?.string : nil
      let state: SignIn.State = connected ? .signedIn : result["claudeInstalled"]?.bool == false ? .notInstalled
        : result["claudeAPIKey"]?.bool == true ? .apiKeyOnly : .signedOut
      let message: String? = switch state {
      case .notInstalled: "Claude uses the Claude Code sign-in on this device. Install Claude Code to sign in."
      case .apiKeyOnly: "Claude Code is signed in with an API key or the Anthropic Console here, not a Claude subscription."
      default: nil
      }
      list.append(SignIn(provider: id, name: name, kind: kind, connected: connected, account: account, state: state,
                         message: message, runtime: .claudeCode))
    }
    return list
  }

  /// A subscription a harness owns, as its harness reports it.
  static func signIn(_ provider: HarnessCredentials.Provider, name: String, status: HarnessCredentials.Status) -> SignIn {
    let harness = provider.harnessName
    let (state, account, message): (SignIn.State, String?, String?) = switch status {
    case .notInstalled: (.notInstalled, nil, "\(name) uses the \(harness) sign-in on this device. Install \(harness) to sign in.")
    case .signedOut: (.signedOut, nil, nil)
    case .signedIn(let account): (.signedIn, account, nil)
    case .apiKeyOnly: (.apiKeyOnly, nil, "\(harness) is signed in with an API key here, not a \(name) subscription.")
    case .needsReconnect(let why): (.needsReconnect, nil, why)
    case .couldNotCheck(let why): (.couldNotCheck, nil, why)
    }
    return SignIn(provider: provider.rawValue, name: name, kind: .subscription, connected: state == .signedIn, account: account,
                  state: state, message: message, runtime: provider.runtime)
  }

  /// A catalog with no models can be intentional. An enabled provider that
  /// failed to answer should leave its last good catalog in place instead.
  package func noProvidersEnabled() async -> Bool {
    guard let secrets = credentials.current else { return false }
    let settings = await secrets.piSettings()
    guard settings["localServers"]?.array?.isEmpty == true, let allowed = settings["providers"]?.array,
          case .object(let connected) = await secrets.piCredentials() else { return false }
    return Set(allowed.compactMap(\.string)).isDisjoint(with: connected.keys)
  }

  /// The models of every provider and model server this machine's credentials reach.
  func models(refresh: Bool) async throws -> [ProviderModel] {
    let secrets = credentials.current
    let credentials = await secrets?.piCredentials() ?? .object([:])
    let servers = await secrets?.piLocalServers() ?? .array([])
    let result = try await control(.object(["action": .string("models"), "credentials": credentials, "refresh": .bool(refresh),
                                            "localServers": servers]))
    return try (result["models"] ?? .array([])).decode([ProviderModel].self)
  }

  /// Runs one control request (`node main.mjs --control`) and returns its result.
  func control(_ request: JSONValue) async throws -> JSONValue {
    guard let node = Resources.node else { throw RuntimeError.failed("Pi Durable needs Node, which is not on this machine.") }
    try FileManager.default.createDirectory(at: data, withIntermediateDirectories: true)
    let child = try ChildProcess(executable: node, arguments: [entry.path, "--control"], directory: data.path,
                                 environment: environment)
    child.send(String(decoding: try Wire.encoder.encode(request), as: UTF8.self))
    do {
      for await line in child.lines {
        guard let message = try? Wire.decoder.decode(JSONValue.self, from: Data(line.utf8)) else { continue }
        if let result = message["result"] {
          await child.stop()
          return result
        } else if let error = message["error"]?.string {
          await child.stop()
          throw RuntimeError.failed(error)
        }
      }
    }
    await child.stop()
    throw RuntimeError.failed("Pi Durable ended without an answer.")
  }
}
