import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import WovenProtocol
import WovenServerCore

extension Resources {
  /// Node for the adapters, Pi Durable and the channels: `WOVEN_NODE`, else the one on the path.
  static var node: String? { ProcessInfo.processInfo.environment["WOVEN_NODE"] ?? ChildProcess.find("node") }
}

/// An ACP adapter as it ships beside the server: a package of the locked graph in `adapters/`.
struct BundledAdapter: Equatable {
  /// The script Node runs, which the package names for `command`.
  var entry: URL
  var version: String

  /// Nil when `folder` does not carry the package, as in a checkout without its packages installed.
  init?(_ harness: Harness, in folder: URL) {
    struct Manifest: Decodable {
      var version: String
      var bin: [String: String]
    }
    guard let package = harness.adapterPackage else { return nil }
    let root = folder.appendingPathComponent("node_modules").appendingPathComponent(package)
    guard let data = try? Data(contentsOf: root.appendingPathComponent("package.json")),
          let manifest = try? JSONDecoder().decode(Manifest.self, from: data),
          let script = manifest.bin[harness.command] else { return nil }
    entry = root.appendingPathComponent(script).standardizedFileURL
    version = manifest.version
    guard FileManager.default.fileExists(atPath: entry.path) else { return nil }
  }
}

/// The runtimes this machine offers: Codex, Claude Code and Grok Build over
/// ACP, OpenCode over its HTTP API, and Pi Durable as a Node child process.
/// Pi Durable's data and runtime logs live under `dataFolder`.
public func standardRuntimes(dataFolder: URL) -> [any Runtime] {
  let signIns = HarnessCredentialSource()
  return [
    acpHarness(.codex, dataFolder: dataFolder, cliVariable: "CODEX_PATH", environment: codexEnvironment, signIns: signIns) { error in
      error.code == ACPError.notFound || (error.code == -32603 && error.message.localizedCaseInsensitiveContains("no rollout found"))
    },
    acpHarness(.claudeCode, dataFolder: dataFolder, cliVariable: "CLAUDE_CODE_EXECUTABLE") { $0.code == ACPError.notFound },
    grokBuild(dataFolder: dataFolder, signIns: signIns),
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
/// The one tool setting turns off both of its question tools,
/// `request_user_input` and `request_user_input_async`.
func codexEnvironment(_ start: RuntimeStart) -> [String: String] {
  codexEnvironment(start, inherited: ProcessInfo.processInfo.environment["CODEX_CONFIG"])
}

/// `inherited` is the settings the server was started with, which a launch
/// with no model to set keeps.
func codexEnvironment(_ start: RuntimeStart, inherited: String?) -> [String: String] {
  var environment = ["CODEX_INTERNAL_ORIGINATOR_OVERRIDE": ACPProfile.clientName]
  var config: [String: JSONValue] = [:]
  if let model = start.launchModel {
    config["model"] = .string(model)
    config["model_reasoning_effort"] = start.launchThinking.map(JSONValue.string)
  } else if let inherited {
    config = (try? JSONDecoder().decode([String: JSONValue].self, from: Data(inherited.utf8))) ?? [:]
  }
  if case .object(var tools)? = config["tools"] {
    // Codex would set this table over the one key, or the key over the table.
    tools["experimental_request_user_input"] = .object(["enabled": .bool(false)])
    config["tools"] = .object(tools)
  } else {
    config["tools.experimental_request_user_input.enabled"] = .bool(false)
  }
  if let data = try? JSONEncoder().encode(config) { environment["CODEX_CONFIG"] = String(decoding: data, as: UTF8.self) }
  return environment
}

private func logFile(_ dataFolder: URL, _ kind: RuntimeKind, _ sessionID: String) -> URL {
  let folder = dataFolder.appendingPathComponent("logs", isDirectory: true)
  try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
  return folder.appendingPathComponent("\(kind.rawValue)-\(sessionID).log")
}

/// A harness whose ACP adapter, which ships beside the server, drives the
/// person's own CLI. Node runs the adapter by its full path, so neither needs
/// anything on the path but the CLI. Only the CLI is ever installed or updated.
func acpHarness(_ kind: RuntimeKind, dataFolder: URL, cliVariable: String,
                environment: @escaping @Sendable (RuntimeStart) -> [String: String] = { _ in [:] },
                adapters: URL = Resources.adapters,
                findCLI: @escaping @Sendable (String) -> String? = { ChildProcess.find($0) },
                signIns: HarnessCredentialSource? = nil,
                maintenance: CLIMaintenance = CLIMaintenance(),
                missing: @escaping @Sendable (ACPError) -> Bool) -> ACPRuntime {
  let harness = Harness.named(kind)
  let maintenance = maintenance.finding(findCLI)
  let name = harness?.displayName ?? kind.rawValue
  let incomplete = "This copy of Woven Matter is missing its \(name) adapter. Install Woven Matter again."
  @Sendable func cliPath() -> String? { harness?.cliCommand.flatMap(findCLI) }
  return ACPRuntime(kind: kind, profile: { start in
    guard let harness else { throw RuntimeError.failed("\(name) is not in the harness catalog.") }
    let use = try await maintenance.use(harness)
    guard let cli = cliPath() else { throw RuntimeError.failed("\(name) is not installed on this machine.") }
    guard let adapter = BundledAdapter(harness, in: adapters) else { throw RuntimeError.failed(incomplete) }
    guard let node = Resources.node else { throw RuntimeError.failed("\(name) needs Node, which is not on this machine.") }
    var variables = environment(start)
    // Without it an adapter looks for a CLI build in its own packages, where none ships.
    variables[cliVariable] = cli
    var tools = start.tools
    #if os(macOS)
    // Only chats need Computer Use prompts. Probes launch the CLI directly.
    if kind == .codex, tools != nil {
      variables["WOVEN_NODE"] = node
      variables["WOVEN_CODEX_CLI"] = cli
      variables[cliVariable] = Resources.harnesses.appendingPathComponent("codex-app-server.sh").path
      tools?.instructions += "\n" + WovenInstructions.codexComputer
    }
    #endif
    return ACPProfile(kind: kind, executable: node, arguments: [adapter.entry.path] + harness.arguments, environment: variables,
                      launchFiles: { RuntimeFiles([adapter.entry.path, cliPath() ?? ""]) },
                      isMissingSession: missing, logFile: logFile(dataFolder, kind, start.sessionID), tools: tools, use: use)
  }, statusCheck: {
    guard let harness else { return RuntimeStatus(runtime: kind, name: name, installed: false, detail: "Not in the harness catalog.") }
    guard let use = try? await maintenance.use(harness) else { return CLIMaintenance.beingChanged(kind, name) }
    defer { use.end() }
    let cli = cliPath(), adapter = BundledAdapter(harness, in: adapters)
    var status = await cliStatus(kind, harness, cli: cli, signIns: signIns?.current, maintenance: maintenance,
                                 missing: cli == nil ? "\(harness.cliCommand ?? harness.command) is not installed."
                                   : adapter == nil ? incomplete : nil)
    status.adapterInstalled = adapter != nil
    status.adapterVersion = adapter?.version
    return status
  }, installer: { request in
    guard let harness else { throw RuntimeError.failed("\(name) is not in the harness catalog.") }
    try await maintenance.carryOut(harness, request)
  }, signIns: signIns)
}

func grokFlags(_ start: RuntimeStart, permission: String) -> [String] {
  var flags = ["--permission-mode", permission]
  if let model = start.launchModel { flags += ["--model", model] }
  if let thinking = start.launchThinking { flags += ["--reasoning-effort", thinking] }
  return flags
}

private func grokBuild(dataFolder: URL, signIns: HarnessCredentialSource) -> ACPRuntime {
  let maintenance = CLIMaintenance()
  let kind = RuntimeKind.grokBuild
  let harness = Harness.named(kind)
  let name = harness?.displayName ?? "Grok Build"
  let modes = (harness?.permissionModes ?? []).map { SessionOption(id: $0.id, name: $0.name) }
  return ACPRuntime(kind: kind, profile: { start in
    guard let harness else { throw RuntimeError.failed("\(name) is not in the harness catalog.") }
    let use = try await maintenance.use(harness)
    guard let grok = ChildProcess.find(harness.command) else { throw RuntimeError.failed("\(name) is not installed on this machine.") }
    // Grok takes its permission mode as a launch flag.
    let permission = start.choices.permission.flatMap { choice in modes.contains { $0.id == choice } ? choice : nil }
      ?? harness.defaultPermission ?? "auto"
    // Its question tool is off. `--disallowed-tools` does not reach `grok agent stdio`.
    return ACPProfile(kind: kind, executable: grok, arguments: grokFlags(start, permission: permission) + harness.arguments,
                      environment: ["GROK_ASK_USER_QUESTION": "0"], launchFiles: { RuntimeFiles([ChildProcess.find(harness.command) ?? ""]) },
                      launchPermissions: modes, launchedPermission: permission, steering: .interject, ownTurnsEndQuietly: true,
                      logFile: logFile(dataFolder, kind, start.sessionID), tools: start.tools, use: use)
  }, statusCheck: {
    guard let harness else { return RuntimeStatus(runtime: kind, name: name, installed: false, detail: "Not in the harness catalog.") }
    guard let use = try? await maintenance.use(harness) else { return CLIMaintenance.beingChanged(kind, name) }
    defer { use.end() }
    let cli = ChildProcess.find(harness.command)
    return await cliStatus(kind, harness, cli: cli, signIns: signIns.current, maintenance: maintenance, missing: cli == nil ? "grok is not installed." : nil)
  }, installer: { request in
    guard let harness else { throw RuntimeError.failed("\(name) is not in the harness catalog.") }
    try await maintenance.carryOut(harness, request)
  }, forget: { handle, directory in
    // Grok keeps a session from its start; it is deleted from Grok's history.
    guard let harness, let use = try? await maintenance.use(harness) else { return }
    defer { use.end() }
    guard let grok = ChildProcess.find(harness.command) else { return }
    await ChildProcess.run(grok, ["sessions", "delete", handle], directory: directory, timeout: .seconds(20))
  }, signIns: signIns)
}

/// What the CLI reports about itself: its version and whether it is signed in.
/// Codex's and Grok Build's sign-ins are the ones Settings → Subscriptions & API
/// Keys shows (`signIns`), as last read, so the two pages agree.
private func cliStatus(_ kind: RuntimeKind, _ harness: Harness, cli: String?, signIns: HarnessCredentials?,
                       maintenance: CLIMaintenance, missing: String?) async -> RuntimeStatus {
  guard let cli else { return RuntimeStatus(runtime: kind, name: harness.displayName, installed: false, detail: missing) }
  var status = await reportedStatus(kind, harness, cli: cli, signIns: signIns, missing: missing)
  await maintenance.describe(&status, harness, at: cli)
  return status
}

private func reportedStatus(_ kind: RuntimeKind, _ harness: Harness, cli: String, signIns: HarnessCredentials?,
                            missing: String?) async -> RuntimeStatus {
  // The version and every status command run at once: the reply waits only for the slowest.
  async let running = ChildProcess.run(cli, ["--version"], mergeErrors: false, leads: true, timeout: .seconds(20))
  if let signIns, let provider = HarnessCredentials.Provider(runtime: kind) {
    let status = await signIns.lastStatus(provider)
    if status != .notInstalled {
      let (signedIn, accounts): (Bool?, [RuntimeAccount]) = switch status {
      case .signedIn(let account): (true, [RuntimeAccount(method: "\(provider.name) subscription", name: account)])
      case .apiKeyOnly: (true, [RuntimeAccount(method: "API key", name: nil)])
      case .signedOut, .needsReconnect, .notInstalled: (false, [])
      case .couldNotCheck: (nil, [])
      }
      let version = await running
      return RuntimeStatus(runtime: kind, name: harness.displayName, installed: true,
                           version: version.status == 0 ? versionNumber(version.output, of: harness) : nil,
                           signedIn: signedIn, accounts: accounts, detail: missing)
    }
  }
  let grokAuth = signIns?.grokAuthFile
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
  let signedIn: Bool? = commands.isEmpty ? nil : results.allSatisfy { $0.1 == 0 }
  let accounts = results.flatMap { reportedAccounts(kind, $0.2, grokAuth: grokAuth) }
  let version = await running
  return RuntimeStatus(runtime: kind, name: harness.displayName, installed: true,
                       version: version.status == 0 ? versionNumber(version.output, of: harness) : nil,
                       signedIn: signedIn, accounts: signedIn == true ? accounts : [], detail: missing)
}

/// The version number in what a harness's `--version` prints to its standard
/// output, with a prerelease's suffix. It is on a line that names the harness
/// ("codex-cli 0.170.0", "grok 1.0.122 (66) [stable]", "2.1.358 (Claude
/// Code)"), or is all there is. Nil for anything else, and when two lines give
/// different ones: a warning's number, or "development", is no version.
func versionNumber(_ text: String, of harness: Harness) -> String? {
  let version = #"v?([0-9]+(?:\.[0-9]+)+(?:-[0-9A-Za-z]+(?:[.-][0-9A-Za-z]+)*)?)(?:\+[0-9A-Za-z.-]+)?"#
  let command = harness.cliCommand ?? harness.command, called = NSRegularExpression.escapedPattern(for: harness.displayName)
  let names = "(?:\(NSRegularExpression.escapedPattern(for: command))(?:-cli)?|\(called))"
  let lines = text.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
  func found(_ pattern: String, _ line: String) -> String? {
    guard let expression = try? NSRegularExpression(pattern: "^(?:\(pattern))$", options: .caseInsensitive),
          let match = expression.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)),
          let range = Range(match.range(at: 1), in: line) else { return nil }
    return String(line[range])
  }
  let named = lines.compactMap { found(#"\#(names) \#(version)(?: [(\[].*)?"#, $0) ?? found(#"\#(version) \(\#(called)\)"#, $0) }
  if let first = named.first { return named.allSatisfy { $0 == first } ? first : nil }
  return lines.count == 1 ? found(version, lines[0]) : nil
}

/// The newest release of a runtime's CLI: the one its own installation would
/// update to. Nil for what comes with Woven Matter.
func latestRelease(_ kind: RuntimeKind) async -> NewestRelease? {
  guard let harness = Harness.named(kind), harness.cliCommand != nil else { return nil }
  let maintenance = CLIMaintenance()
  return await (kind == .openCode ? maintenance.finding { _ in OpenCodeRuntime.find() } : maintenance).newestRelease(harness)
}
