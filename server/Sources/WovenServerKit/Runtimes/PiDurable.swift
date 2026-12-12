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
public final class PiDurableRuntime: Runtime {
  public var kind: RuntimeKind { .piDurable }
  /// The subscriptions Pi Durable signs in to, whose credentials stay on this machine.
  static let subscriptions = ["openai-codex", claude, "xai"]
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
    var environment = ["WOVEN_PI_DATA": data.path]
    if let root = selectedSDK.root { environment["WOVEN_PI_SDK"] = root.path }
    return environment
  }

  // A separately updated SDK can outlive the app that installed it. Recheck
  // for each child and give Node the resolved folder, so status and new
  // sessions agree even when the bundle caught up with the external SDK.
  var selectedSDK: (root: URL?, version: String?) {
    let external = data.appendingPathComponent("sdk/current").resolvingSymlinksInPath()
    func version(_ root: URL) -> String? {
      let file = root.appendingPathComponent("node_modules/@earendil-works/pi-durable/package.json")
      guard let bytes = try? Data(contentsOf: file) else { return nil }
      return (try? JSONDecoder().decode([String: JSONValue].self, from: bytes))?["version"]?.string
    }
    func newer(_ installed: String, than bundled: String) -> Bool {
      // Ignore build metadata. A stable npm release wins over a matching prerelease.
      func parts(_ version: String) -> [Substring] {
        version.prefix { $0 != "+" }.split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false)
      }
      let a = parts(installed), b = parts(bundled)
      let order = String(a[0]).compare(String(b[0]), options: .numeric)
      if order != .orderedSame { return order == .orderedDescending }
      if a.count != b.count { return a.count < b.count }
      return a.count > 1 && String(a[1]).compare(String(b[1]), options: .numeric) == .orderedDescending
    }
    let bundled = version(agent)
    if let installed = version(external), bundled.map({ newer(installed, than: $0) }) ?? true {
      return (external, installed)
    }
    return (nil, bundled)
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
      handleRequest: { method, _ in
        let secrets = credentials.current
        switch method {
        case "woven/credentials":
          return .object(["credentials": await secrets?.piCredentials(subscriptions: Self.subscriptions) ?? .object([:])])
        case "woven/settings":
          return .object(["settings": await secrets?.piSettings() ?? .object([:])])
        default:
          throw RuntimeError.failed("Woven Matter does not offer \(method).")
        }
      },
      handleNotification: { method, params in
        // A subscription the SDK renewed: keep the new credential.
        guard method == "woven/credentials/update", let provider = params["provider"]?.string,
              Self.subscriptions.contains(provider), let credential = params["credential"] else { return }
        try? await credentials.current?.setSubscription(provider, credential)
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
    guard let version = selectedSDK.version else {
      return RuntimeStatus(runtime: kind, name: name, installed: false, detail: "Its SDK is not installed.")
    }
    // A model server's models need no sign-in.
    let servers = (try? await credentials.current?.localModelServers()) ?? []
    let signIns = await self.signIns()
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
    _ = try await control(.object(["action": .string("update-sdk")]), events: { _ in }, answers: nil)
  }

  // MARK: Sign-ins

  /// Every provider Pi Durable reaches, with whether this machine is connected.
  func signIns() async -> [SignIn]? {
    guard let result = try? await control(.object(["action": .string("providers")]), events: { _ in }, answers: nil),
          let providers = result["providers"]?.array else { return nil }
    let secrets = credentials.current
    // The Claude subscription is Claude Code's own sign-in on this machine. Its saved
    // marker follows what Claude Code says, and stays when Claude Code gave no answer.
    if let secrets, let signedIn = result["claudeSignedIn"]?.bool {
      let saved = ((try? await secrets.subscription(Self.claude)) ?? nil) != nil
      if signedIn != saved { try? await secrets.setSubscription(Self.claude, signedIn ? .object(["type": .string("native")]) : nil) }
    }
    let keys = (try? await secrets?.apiKeys()) ?? [:]
    var list: [SignIn] = []
    for provider in providers {
      guard let id = provider["id"]?.string else { continue }
      let kind: SignIn.Kind = provider["kind"]?.string == "subscription" ? .subscription : .apiKey
      let connected = kind == .apiKey ? keys[id] != nil : ((try? await secrets?.subscription(id)) ?? nil) != nil
      // Claude's account is the one Claude Code names now, never a saved copy.
      let account = id == Self.claude && connected ? result["claudeAccount"]?.string : nil
      list.append(SignIn(provider: id, name: provider["name"]?.string ?? id, kind: kind, connected: connected, account: account))
    }
    return list
  }

  /// A catalog with no models can be intentional. An enabled provider that
  /// failed to answer should leave its last good catalog in place instead.
  func noProvidersEnabled() async -> Bool {
    guard let secrets = credentials.current else { return false }
    let settings = await secrets.piSettings()
    guard settings["localServers"]?.array?.isEmpty == true, let allowed = settings["providers"]?.array,
          case .object(let connected) = await secrets.piCredentials(subscriptions: Self.subscriptions) else { return false }
    return Set(allowed.compactMap(\.string)).isDisjoint(with: connected.keys)
  }

  /// The models of every provider and model server this machine's credentials reach.
  func models(refresh: Bool) async throws -> [ProviderModel] {
    let secrets = credentials.current
    let credentials = await secrets?.piCredentials(subscriptions: Self.subscriptions) ?? .object([:])
    let servers = await secrets?.piLocalServers() ?? .array([])
    let result = try await control(.object(["action": .string("models"), "credentials": credentials, "refresh": .bool(refresh),
                                            "localServers": servers]),
                                   events: { _ in }, answers: nil)
    return try (result["models"] ?? .array([])).decode([ProviderModel].self)
  }

  /// Runs one control request (`node main.mjs --control`): its events go to
  /// `events`, prompts are answered from `answers`, and its result is returned.
  func control(_ request: JSONValue, events: @escaping @Sendable (JSONValue) async -> Void,
               answers: AsyncStream<(id: String, answer: String)>?) async throws -> JSONValue {
    guard let node = Resources.node else { throw RuntimeError.failed("Pi Durable needs Node, which is not on this machine.") }
    try FileManager.default.createDirectory(at: data, withIntermediateDirectories: true)
    let child = try ChildProcess(executable: node, arguments: [entry.path, "--control"], directory: data.path,
                                 environment: environment)
    child.send(String(decoding: try Wire.encoder.encode(request), as: UTF8.self))
    let answering = answers.map { answers in
      Task {
        for await (id, answer) in answers {
          if let line = try? Wire.encoder.encode(JSONValue.object(["answerTo": .string(id), "answer": .string(answer)])) {
            child.send(String(decoding: line, as: UTF8.self))
          }
        }
      }
    }
    defer { answering?.cancel() }
    do {
      for await line in child.lines {
        guard let message = try? Wire.decoder.decode(JSONValue.self, from: Data(line.utf8)) else { continue }
        if let event = message["event"] {
          await events(event)
        } else if let result = message["result"] {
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
