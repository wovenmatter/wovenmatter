import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import WovenProtocol
import WovenServerCore

extension Resources {
  /// Node for the adapters and Pi Durable: `WOVEN_NODE`, else the one on the path.
  static var node: String? { ProcessInfo.processInfo.environment["WOVEN_NODE"] ?? ChildProcess.find("node") }

  /// The npm that ships beside the server, run with `node`: the Mac app's in
  /// `default-agent/lib/npm`, a Linux release's in its Node. Nil without either.
  static var npm: [String]? {
    guard let node else { return nil }
    let scripts = [defaultAgent.appendingPathComponent("lib/npm/bin/npm-cli.js"),
                   root.appendingPathComponent("node/lib/node_modules/npm/bin/npm-cli.js")]
    return scripts.first { FileManager.default.fileExists(atPath: $0.path) }.map { [node, $0.path] }
  }
}

/// The runtimes this machine offers: Codex, Claude Code, Grok Build and
/// Antigravity over ACP, OpenCode over its HTTP API, and Pi Durable as a Node
/// child process.
/// Adapters, Pi Durable's data and runtime logs live under `dataFolder`.
public func standardRuntimes(dataFolder: URL) -> [any Runtime] {
  [
    acpHarness(.codex, dataFolder: dataFolder, cliVariable: "CODEX_PATH", environment: codexEnvironment) { error in
      error.code == ACPError.notFound || (error.code == -32603 && error.message.localizedCaseInsensitiveContains("no rollout found"))
    },
    acpHarness(.claudeCode, dataFolder: dataFolder, cliVariable: "CLAUDE_CODE_EXECUTABLE") { $0.code == ACPError.notFound },
    grokBuild(dataFolder: dataFolder),
    antigravity(dataFolder: dataFolder),
    OpenCodeRuntime(dataFolder: dataFolder),
    PiDurableRuntime(dataFolder: dataFolder),
  ]
}

/// What Codex's adapter starts with. Codex's model catalog, which lists the
/// speeds each model offers the account, is the one for Woven's originator
/// from the moment it starts, as its requests are (`clientInfo`), not the
/// plain CLI's. Supply the chat's model and effort as Codex settings so
/// thread/resume gets them even before the adapter applies its ACP options.
/// Leave a model or effort absent from this machine's catalog to Codex.
func codexEnvironment(_ start: RuntimeStart) -> [String: String] {
  var environment = ["CODEX_INTERNAL_ORIGINATOR_OVERRIDE": ACPProfile.clientName]
  if let model = start.launchModel {
    var config = ["model": model]
    config["model_reasoning_effort"] = start.launchThinking
    if let data = try? JSONEncoder().encode(config) { environment["CODEX_CONFIG"] = String(decoding: data, as: UTF8.self) }
  }
  return environment
}

private func logFile(_ dataFolder: URL, _ kind: RuntimeKind, _ sessionID: String) -> URL {
  let folder = dataFolder.appendingPathComponent("logs", isDirectory: true)
  try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
  return folder.appendingPathComponent("\(kind.rawValue)-\(sessionID).log")
}

/// A harness whose ACP adapter (installed under the data folder) drives the
/// person's own CLI. The server installs the adapter itself, with the npm that
/// ships beside it, as soon as it sees the CLI without one, and a session that
/// starts meanwhile waits for it. Installing an adapter never touches the CLI.
func acpHarness(_ kind: RuntimeKind, dataFolder: URL, cliVariable: String,
                environment: @escaping @Sendable (RuntimeStart) -> [String: String] = { _ in [:] },
                npm: [String]? = Resources.npm,
                findCLI: @escaping @Sendable (String) -> String? = { ChildProcess.find($0) },
                missing: @escaping @Sendable (ACPError) -> Bool) -> ACPRuntime {
  let prefix = dataFolder.appendingPathComponent("harnesses", isDirectory: true)
  let harness = Harness.named(kind)
  let name = harness?.displayName ?? kind.rawValue
  let adapter = prefix.appendingPathComponent("bin").appendingPathComponent(harness?.command ?? "")
  let key = adapter.path
  @Sendable func cliPath() -> String? { harness?.cliCommand.flatMap(findCLI) }
  @Sendable func hasAdapter() -> Bool { FileManager.default.isExecutableFile(atPath: adapter.path) }
  @Sendable func installTask(_ cli: String) async -> Task<Void, any Error> {
    await AdapterInstalls.shared.start(key, cli: cli) {
      guard let package = harness?.adapterPackage else { throw RuntimeError.failed("\(name) has no adapter in the harness catalog.") }
      try await installAdapter(package, prefix: prefix, cli: cli, npm: npm)
    }
  }
  return ACPRuntime(kind: kind, profile: { start in
    guard let harness, let cli = cliPath() else {
      throw RuntimeError.failed("\(name) is not installed on this machine.")
    }
    if !hasAdapter() { try await installTask(cli).value }
    var variables = environment(start)
    variables[cliVariable] = cli
    var executable = adapter.path
    var arguments = harness.arguments
    var tools = start.tools
    #if os(macOS)
    if kind == .codex, let node = Resources.node {
      // Use the same Node as adapter installation, even with launchd's
      // minimal PATH. Leave the person's PATH alone for the CLI and tools.
      executable = node
      arguments.insert(adapter.path, at: 0)
      // Only chats need Computer Use prompts. Probes launch the CLI directly.
      if tools != nil {
        variables["WOVEN_NODE"] = node
        variables["WOVEN_CODEX_CLI"] = cli
        variables[cliVariable] = Resources.harnesses.appendingPathComponent("codex-app-server.sh").path
        tools?.instructions += "\n" + WovenInstructions.codexComputer
      }
    }
    #endif
    return ACPProfile(kind: kind, executable: executable, arguments: arguments, environment: variables,
                      launchFiles: { RuntimeFiles([adapter.path, cliPath() ?? ""]) },
                      isMissingSession: missing, logFile: logFile(dataFolder, kind, start.sessionID), tools: tools)
  }, statusCheck: {
    guard let harness else { return RuntimeStatus(runtime: kind, name: name, installed: false, detail: "Not in the harness catalog.") }
    let cli = cliPath()
    var installing = false, failure: String?
    if let cli, !hasAdapter() {
      failure = await AdapterInstalls.shared.failure(key, cli: cli)
      if failure == nil { _ = await installTask(cli) }
      installing = await AdapterInstalls.shared.isRunning(key)
    }
    let adapterHere = hasAdapter()
    var status = await cliStatus(kind, harness, cli: cli,
                                 missing: cli == nil ? "\(harness.cliCommand ?? harness.command) is not installed."
                                   : adapterHere || installing ? nil : failure ?? "Its ACP adapter is not installed.")
    status.adapterInstalled = adapterHere
    status.adapterVersion = adapterHere ? installedAdapterVersion(adapter) : nil
    status.installingAdapter = installing && !adapterHere
    return status
  }, installer: {
    guard let harness else { throw RuntimeError.failed("\(name) is not in the harness catalog.") }
    // The CLI is installed when it is missing and updated only when everything
    // is here already (the person asked for an update); a missing adapter is
    // installed alone.
    if cliPath() == nil || hasAdapter() { try await installCLI(harness) }
    guard let cli = cliPath() else { throw RuntimeError.failed("\(name) is not installed on this machine.") }
    await AdapterInstalls.shared.forget(key)
    try await installTask(cli).value
  })
}

/// The version `harnesses/install-adapter.mjs` verified for the adapter that
/// `link` runs: its link points at `<generation>/node_modules/.bin/<command>`,
/// beside that generation's `verification.json`.
func installedAdapterVersion(_ link: URL) -> String? {
  guard let target = try? FileManager.default.destinationOfSymbolicLink(atPath: link.path) else { return nil }
  let generation = URL(fileURLWithPath: target, relativeTo: link.deletingLastPathComponent())
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
  guard let data = try? Data(contentsOf: generation.appendingPathComponent("verification.json")),
        let record = try? JSONDecoder().decode([String: JSONValue].self, from: data) else { return nil }
  return record["adapterVersion"]?.string
}

/// Adapter installs in progress, and the last one that failed, by adapter path.
/// A status read tries a failed install again once the CLI found is another
/// one or ten minutes have passed; `InstallRuntime` or a new session tries
/// again at once. Each failure is written to the server's log.
actor AdapterInstalls {
  struct Failure {
    var message: String
    var cli: String
    var at: ContinuousClock.Instant
  }

  static let shared = AdapterInstalls()
  static let retryAfter = Duration.seconds(600)
  private var running: [String: Task<Void, any Error>] = [:]
  private var failures: [String: Failure] = [:]

  func isRunning(_ key: String) -> Bool { running[key] != nil }
  /// Why the last install for `cli` failed, while that is still the answer.
  func failure(_ key: String, cli: String) -> String? {
    guard let failure = failures[key], failure.cli == cli, ContinuousClock.now - failure.at < Self.retryAfter else { return nil }
    return failure.message
  }
  func forget(_ key: String) { failures[key] = nil }

  /// The install running for `key`, or a new one running `body`.
  func start(_ key: String, cli: String, _ body: @escaping @Sendable () async throws -> Void) -> Task<Void, any Error> {
    if let task = running[key] { return task }
    failures[key] = nil
    let task = Task {
      do {
        try await body()
        self.finish(key, nil)
      } catch {
        let message = "\(error)"
        FileHandle.standardError.write(Data("woven-server: the adapter at \(key) for \(cli) did not install: \(message)\n".utf8))
        self.finish(key, Failure(message: message, cli: cli, at: .now))
        throw error
      }
    }
    running[key] = task
    return task
  }

  private func finish(_ key: String, _ failure: Failure?) {
    running[key] = nil
    failures[key] = failure
  }
}

func grokFlags(_ start: RuntimeStart, permission: String) -> [String] {
  var flags = ["--permission-mode", permission]
  if let model = start.launchModel { flags += ["--model", model] }
  if let thinking = start.launchThinking { flags += ["--reasoning-effort", thinking] }
  return flags
}

private func grokBuild(dataFolder: URL) -> ACPRuntime {
  let kind = RuntimeKind.grokBuild
  let harness = Harness.named(kind)
  let name = harness?.displayName ?? "Grok Build"
  let modes = (harness?.permissionModes ?? []).map { SessionOption(id: $0.id, name: $0.name) }
  return ACPRuntime(kind: kind, profile: { start in
    guard let harness, let grok = ChildProcess.find(harness.command) else {
      throw RuntimeError.failed("\(name) is not installed on this machine.")
    }
    // Grok takes its permission mode as a launch flag.
    let permission = start.choices.permission.flatMap { choice in modes.contains { $0.id == choice } ? choice : nil }
      ?? harness.defaultPermission ?? "auto"
    return ACPProfile(kind: kind, executable: grok, arguments: grokFlags(start, permission: permission) + harness.arguments,
                      environment: [:], launchFiles: { RuntimeFiles([ChildProcess.find(harness.command) ?? ""]) },
                      launchPermissions: modes, launchedPermission: permission, steering: .interject, ownTurnsEndQuietly: true,
                      logFile: logFile(dataFolder, kind, start.sessionID), tools: start.tools)
  }, statusCheck: {
    guard let harness else { return RuntimeStatus(runtime: kind, name: name, installed: false, detail: "Not in the harness catalog.") }
    let cli = ChildProcess.find(harness.command)
    return await cliStatus(kind, harness, cli: cli, missing: cli == nil ? "grok is not installed." : nil)
  }, installer: {
    guard let harness else { throw RuntimeError.failed("\(name) is not in the harness catalog.") }
    try await installCLI(harness)
  }, forget: { handle, directory in
    // Grok keeps a session from its start; it is deleted from Grok's history.
    guard let harness, let grok = ChildProcess.find(harness.command) else { return }
    await ChildProcess.run(grok, ["sessions", "delete", handle], directory: directory, timeout: .seconds(20))
  })
}

/// Antigravity's own CLI, `agy acp`, speaking ACP on its standard I/O. Its
/// one permission mode is a launch flag; it remembers which sign-in it was
/// last told to use and is told the Google sign-in `agy acp --login` keeps.
private func antigravity(dataFolder: URL) -> ACPRuntime {
  let kind = RuntimeKind.antigravity
  let harness = Harness.named(kind)
  let name = harness?.displayName ?? "Antigravity"
  let modes = (harness?.permissionModes ?? []).map { SessionOption(id: $0.id, name: $0.name) }
  return ACPRuntime(kind: kind, profile: { start in
    guard let harness, let agy = ChildProcess.find(harness.command) else {
      throw RuntimeError.failed("\(name) is not installed on this machine.")
    }
    // Each permission mode's id is its launch flag.
    let permission = start.choices.permission.flatMap { choice in modes.contains { $0.id == choice } ? choice : nil }
      ?? harness.defaultPermission
    let signIn = ACPSignIn(name: name, method: "oauth-personal") { await signedIn(harness, cli: agy) == true }
    return ACPProfile(kind: kind, executable: agy, arguments: harness.arguments + (permission.map { ["--\($0)"] } ?? []),
                      environment: [:], launchFiles: { RuntimeFiles([ChildProcess.find(harness.command) ?? ""]) },
                      launchPermissions: modes, launchedPermission: permission, permissionFixedAtLaunch: true,
                      signIn: signIn, steering: .prompt, repliesEndWithUsage: true,
                      logFile: logFile(dataFolder, kind, start.sessionID), tools: start.tools)
  }, statusCheck: {
    guard let harness else { return RuntimeStatus(runtime: kind, name: name, installed: false, detail: "Not in the harness catalog.") }
    let cli = ChildProcess.find(harness.command)
    return await cliStatus(kind, harness, cli: cli, missing: cli == nil ? "agy is not installed." : nil)
  }, installer: {
    guard let harness else { throw RuntimeError.failed("\(name) is not in the harness catalog.") }
    try await installCLI(harness)
  }, forget: { handle, directory in
    // Antigravity keeps a session from its start; it is deleted from its history.
    guard let harness, let agy = ChildProcess.find(harness.command) else { return }
    await ChildProcess.run(agy, ["conversations", "clean", "--yes", handle], directory: directory, timeout: .seconds(20))
  })
}

/// Whether every status command the catalog gives says the CLI is signed in;
/// nil when it gives none.
private func signedIn(_ harness: Harness, cli: String) async -> Bool? {
  await statusResults(harness, cli: cli).signedIn
}

private func statusResults(_ harness: Harness, cli: String) async -> (signedIn: Bool?, outputs: [String]) {
  let commands = harness.authentication?.statusCommands ?? []
  let results = await withTaskGroup(of: (Int, Int32, String).self) { group in
    for (index, command) in commands.enumerated() {
      group.addTask {
        let result = await harnessShell(command, cli: cli, timeout: .seconds(30))
        return (index, result.status, result.output)
      }
    }
    var results: [(Int, Int32, String)] = []
    for await result in group { results.append(result) }
    return results.sorted { $0.0 < $1.0 }
  }
  return (commands.isEmpty ? nil : results.allSatisfy { $0.1 == 0 }, results.map(\.2))
}

/// What the CLI reports about itself: its version and whether it is signed in.
private func cliStatus(_ kind: RuntimeKind, _ harness: Harness, cli: String?, missing: String?) async -> RuntimeStatus {
  guard let cli else { return RuntimeStatus(runtime: kind, name: harness.displayName, installed: false, detail: missing) }
  // The version and every status command run at once: the reply waits only for the slowest.
  async let running = ChildProcess.run(cli, ["--version"], timeout: .seconds(20))
  let (signedIn, outputs) = await statusResults(harness, cli: cli)
  let accounts = outputs.flatMap { reportedAccounts(kind, $0) }
  let version = await running
  return RuntimeStatus(runtime: kind, name: harness.displayName, installed: true,
                       version: version.status == 0 ? versionNumber(version.output) : nil,
                       signedIn: signedIn, accounts: signedIn == true ? accounts : [], detail: missing)
}

/// The version number in what a `--version` prints ("codex-cli 0.170.0" → "0.170.0").
func versionNumber(_ text: String) -> String? {
  let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
  guard let range = trimmed.range(of: #"[0-9]+(\.[0-9]+)+"#, options: .regularExpression) else {
    return trimmed.isEmpty ? nil : trimmed
  }
  return String(trimmed[range])
}

/// The newest published release of a runtime, from the npm registry.
func latestRelease(_ kind: RuntimeKind) async -> String? {
  guard let package = Harness.named(kind)?.latestPackage,
        let url = URL(string: "https://registry.npmjs.org/\(package)/latest") else { return nil }
  let request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
  guard let (data, response) = try? await URLSession.shared.data(for: request),
        (response as? HTTPURLResponse)?.statusCode == 200,
        let version = (try? JSONDecoder().decode([String: JSONValue].self, from: data))?["version"]?.string else { return nil }
  return version
}

/// Installs the CLI with the vendor's installer when it is missing, or runs
/// its updater when it is there. Always the latest release.
private func installCLI(_ harness: Harness) async throws {
  let present = (harness.cliCommand ?? harness.command).isEmpty ? false
    : ChildProcess.find(harness.cliCommand ?? harness.command) != nil
  guard let command = present ? harness.update?.command : harness.install?.command else { return }
  let result = await ChildProcess.shell(command, timeout: .seconds(600))
  guard result.status == 0 else {
    throw RuntimeError.failed("\(command) failed: \(result.output.suffix(2000))")
  }
}

/// Installs the latest release of an ACP adapter into `prefix`, verified,
/// with `harnesses/install-adapter.mjs` and the npm that ships beside the server.
private func installAdapter(_ package: String, prefix: URL, cli: String, npm: [String]?) async throws {
  guard let node = Resources.node, let npm, let first = npm.first else {
    throw RuntimeError.failed("Installing an adapter needs the Node and npm that ship with Woven Matter.")
  }
  let latest = await ChildProcess.run(first, Array(npm.dropFirst()) + ["view", package, "version"], mergeErrors: false,
                                      timeout: .seconds(60))
  let version = latest.output.trimmingCharacters(in: .whitespacesAndNewlines)
  guard latest.status == 0, !version.isEmpty else {
    throw RuntimeError.failed("npm could not find \(package): \(latest.output + latest.errors)")
  }
  let selection: JSONValue = .object(["prefix": .string(prefix.path), "adapter": .string(package), "adapterVersion": .string(version),
                                      "npm": .array(npm.map { .string($0) }), "cli": .string(cli)])
  let text = String(decoding: try Wire.encoder.encode(selection), as: UTF8.self)
  let result = await ChildProcess.run(node, [Resources.harnesses.appendingPathComponent("install-adapter.mjs").path, text],
                                      timeout: .seconds(600))
  guard result.status == 0 else {
    let reason = result.output.trimmingCharacters(in: .whitespacesAndNewlines).suffix(2000)
    throw RuntimeError.failed("Installing \(package) failed: \(reason)")
  }
}
