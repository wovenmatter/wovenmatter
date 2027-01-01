import Foundation
import Synchronization
import Testing
import WovenProtocol
@testable import WovenServerKit

@Test
func harnessUpdatesCompareTheInstalledCLIWithItsPublishedPackage() throws {
  let packages: [RuntimeKind: String] = [
    .codex: "@openai/codex", .claudeCode: "@anthropic-ai/claude-code", .openCode: "@opencode/cli",
    .grokBuild: "@xai-official/grok"
  ]
  for (kind, package) in packages {
    #expect(Harness.named(kind)?.latestPackage == package)
  }
  // It comes with Woven Matter, so no release of its own is offered.
  let pi = try #require(Harness.named(.piDurable))
  #expect(pi.latestPackage == nil && pi.install == nil && pi.update == nil)
  for (kind, output) in [(RuntimeKind.codex, "codex-cli 0.9.4"), (.claudeCode, "0.9.4 (Claude Code)")] {
    var status = RuntimeStatus(runtime: kind, name: kind.rawValue, installed: true, version: versionNumber(output))
    #expect(status.version == "0.9.4")
    status.latestVersion = "0.10.0"
    #expect(status.updateAvailable)
    status.version = "0.10.0"
    #expect(!status.updateAvailable)
  }
}

/// An `adapters/` folder with a stand-in package for `kind`'s adapter.
private func standInAdapter(_ kind: RuntimeKind, in folder: URL, script: String = "") throws -> URL {
  let harness = try #require(Harness.named(kind))
  let package = folder.appendingPathComponent("adapters/node_modules").appendingPathComponent(try #require(harness.adapterPackage))
  try FileManager.default.createDirectory(at: package.appendingPathComponent("dist"), withIntermediateDirectories: true)
  try #"{"version":"3.2.1","bin":{"\#(harness.command)":"dist/index.js"}}"#
    .write(to: package.appendingPathComponent("package.json"), atomically: true, encoding: .utf8)
  try script.write(to: package.appendingPathComponent("dist/index.js"), atomically: true, encoding: .utf8)
  return folder.appendingPathComponent("adapters")
}

/// The adapter comes with the server: a harness is ready as soon as its CLI is
/// there, whatever an earlier release left in the data folder, and installing
/// runs the vendor's installer for a missing CLI and nothing for one that is here.
@Test(.enabled(if: Resources.node != nil))
func aHarnessNeedsOnlyItsCLI() async throws {
  let folder = FileManager.default.temporaryDirectory.appendingPathComponent("woven-harness-\(UUID().uuidString)")
  defer { try? FileManager.default.removeItem(at: folder) }
  let data = folder.appendingPathComponent("data")
  // An adapter an earlier release downloaded.
  let earlier = data.appendingPathComponent("harnesses/bin/codex-acp")
  try FileManager.default.createDirectory(at: earlier.deletingLastPathComponent(), withIntermediateDirectories: true)
  try "#!/bin/sh\nexit 1\n".write(to: earlier, atomically: true, encoding: .utf8)
  try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: earlier.path)
  let cli = folder.appendingPathComponent("codex")
  let ran = Mutex<[[String]]>([])
  let adapters = try standInAdapter(.codex, in: folder)
  var maintenance = CLIMaintenance()
  maintenance.updates = CLIUpdates(folder: folder.appendingPathComponent("shared/updates"))
  let run = maintenance.run
  maintenance.run = { executable, arguments, environment, timeout in
    guard executable == "/bin/sh" else { return await run(executable, arguments, environment, timeout) }
    ran.withLock { $0.append(arguments) }
    try? "#!/bin/sh\necho codex-cli 1.2.3\n".write(to: cli, atomically: true, encoding: .utf8)
    try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: cli.path)
    return (0, "")
  }
  let runtime = acpHarness(.codex, dataFolder: data, cliVariable: "CODEX_PATH", adapters: adapters,
                           findCLI: { _ in FileManager.default.isExecutableFile(atPath: cli.path) ? cli.path : nil },
                           maintenance: maintenance) { _ in false }
  let before = await runtime.status()
  #expect(!before.installed && before.detail == "codex is not installed.")
  try await runtime.install()
  let status = await runtime.status()
  #expect(status.isReady && status.detail == nil && status.version == "1.2.3" && status.adapterVersion == "3.2.1")
  try await runtime.install(RuntimeInstall(intent: .install))
  #expect(ran.withLock { $0 } == [["-c", try #require(Harness.named(.codex)?.install?.command)]])

  // Node and the adapter by their full paths, and the CLI itself for a probe.
  let profile = try await runtime.profile(RuntimeStart(sessionID: "options", directory: folder.path, nativeHandle: nil))
  #expect(profile.executable == Resources.node)
  #expect(profile.arguments == [adapters.appendingPathComponent("node_modules/@agentclientprotocol/codex-acp/dist/index.js").path])
  #expect(profile.environment["CODEX_PATH"] == cli.path)

  // Without its adapter the copy of Woven Matter is at fault, and nothing is downloaded.
  let broken = acpHarness(.codex, dataFolder: data, cliVariable: "CODEX_PATH", adapters: folder, findCLI: { _ in cli.path }) { _ in false }
  let missing = await broken.status()
  #expect(missing.installed && !missing.isReady && missing.detail?.contains("missing its Codex adapter") == true)
}

@Test func piDurableIsNeverInstalledOrUpdatedByItself() async throws {
  let folder = FileManager.default.temporaryDirectory.appendingPathComponent("woven-pi-\(UUID().uuidString)")
  await #expect(throws: ProtocolError.self) { try await PiDurableRuntime(dataFolder: folder, agent: folder).install() }
  #expect(!FileManager.default.fileExists(atPath: folder.path))
}

/// What earlier releases downloaded goes once nothing runs on it, and only
/// that: a command someone put in the folder stays.
@Test func packagesFromEarlierReleasesGoOnceNothingUsesThem() throws {
  let manager = FileManager.default
  let data = manager.temporaryDirectory.appendingPathComponent("woven-earlier-\(UUID().uuidString)")
  defer { try? manager.removeItem(at: data) }
  let generation = data.appendingPathComponent("harnesses/Installations/adapter-a/node_modules/.bin/codex-acp")
  let update = data.appendingPathComponent("pi-durable/sdk/20260101-a/package.json")
  let store = data.appendingPathComponent("pi-durable/pi-durable.sqlite")
  let own = data.appendingPathComponent("harnesses/bin/own")
  let adapter = data.appendingPathComponent("harnesses/bin/codex-acp"), current = data.appendingPathComponent("pi-durable/sdk/current")
  for file in [generation, update, store, own] {
    try manager.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data("kept".utf8).write(to: file)
  }
  try manager.createSymbolicLink(atPath: adapter.path, withDestinationPath: generation.path)
  try manager.createSymbolicLink(atPath: current.path, withDestinationPath: "20260101-a")
  func here(_ files: URL...) -> Bool { files.allSatisfy { manager.fileExists(atPath: $0.path) } }

  let config = data.appendingPathComponent("channels-runtime/config.json").path
  for running in [["node \(adapter.path)"], ["node /App/default-agent/src/main.mjs"], ["node /App/channels/src/cli.ts serve --config \(config)"], nil] {
    EarlierPackages.remove(from: data) { running }
    #expect(here(generation, update, adapter, current))
  }
  EarlierPackages.remove(from: data) { ["node /another/harnesses/bin/codex-acp", "/usr/bin/codex"] }
  #expect(!here(generation) && !here(update) && !here(adapter) && !here(current))
  #expect(here(store, own))
  try manager.removeItem(at: own)
  EarlierPackages.remove(from: data) { [] }
  #expect(!here(data.appendingPathComponent("harnesses")))
}

@Test(.enabled(if: Resources.node != nil))
func codexPreservesComputerUsePromptsWithoutChangingTurnPolicy() async throws {
  let folder = FileManager.default.temporaryDirectory.appendingPathComponent("woven-codex-\(UUID().uuidString)")
  defer { try? FileManager.default.removeItem(at: folder) }
  let bin = folder.appendingPathComponent("harnesses/bin")
  try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
  let cli = bin.appendingPathComponent("codex")
  try """
    #!/bin/sh
    [ "$CODEX_PATH" = "$0" ] && [ "$1" = app-server ] && [ "$2" = -c ] && [ "$3" = 'test setting' ] || exit 1
    cat

    """.write(to: cli, atomically: true, encoding: .utf8)
  try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: cli.path)
  let adapters = try standInAdapter(.codex, in: folder, script: """
    const { spawnSync } = require('node:child_process');
    const child = spawnSync(process.env.CODEX_PATH, ['app-server', '-c', 'test setting'], { stdio: ['inherit', 'pipe', 'inherit'] });
    if (child.stdout) process.stdout.write(child.stdout);
    process.exitCode = child.status ?? 1;
    """)
  let runtime = acpHarness(.codex, dataFolder: folder, cliVariable: "CODEX_PATH", adapters: adapters, findCLI: { _ in cli.path }) { _ in false }
  let tools = ToolKeys(socketPath: "").access(.session("chat"))
  let profile = try await runtime.profile(RuntimeStart(sessionID: "chat", directory: folder.path, nativeHandle: nil, tools: tools))
  var environment = profile.environment
  let launcher = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
    .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("harnesses/codex-app-server.sh")
  #if os(macOS)
  #expect(environment["CODEX_PATH"] == Resources.harnesses.appendingPathComponent("codex-app-server.sh").path)
  #expect(profile.tools?.instructions.contains("cua_repl") == true)
  // The adapter and the wrapper need no Node on the path, as launchd's has none.
  environment["PATH"] = "/usr/bin:/bin"
  #else
  // Linux launches the CLI directly. Also exercise the Mac filter in CI.
  #expect(environment["CODEX_PATH"] == cli.path)
  environment["WOVEN_CODEX_CLI"] = cli.path
  environment["WOVEN_NODE"] = Resources.node
  #endif
  // Direct swift test can inherit WOVEN_RESOURCES from an installed app.
  environment["CODEX_PATH"] = launcher.path
  let input = folder.appendingPathComponent("requests")
  let request = #"""
    {"id":42,"method":"mcpServer/elicitation/request","params":{"serverName":"cua_repl","mode":"form",
    "message":"Allow Computer Use to use \"Preview\"?","requestedSchema":{"type":"object","properties":{}},
    "_meta":{"codex_approval_kind":"mcp_tool_call","connector_id":"computer-use","persist":["session"],
    "subtitle":"Example risk warning","tool_params":{"app":"com.apple.Preview"}}}}
    """#.replacingOccurrences(of: "\n", with: "")
  let others = [request.replacingOccurrences(of: "computer-use", with: "other").replacingOccurrences(of: "cua_repl", with: "other"),
                #"{"method":"turn/start","params":{"approvalPolicy":"never","approvalsReviewer":"user","sandboxPolicy":{"type":"dangerFullAccess"}}}"#,
                #"{"id":42,"result":{"action":"cancel"}}"#]
  try ([request] + others).joined(separator: "\n").write(to: input, atomically: true, encoding: .utf8)
  let result = await ChildProcess.run(profile.executable, profile.arguments, environment: environment, input: input)
  try #require(result.status == 0, "\(result.output) \(result.errors)")
  let lines = result.output.split(separator: "\n").map(String.init)
  #expect(Array(lines.dropFirst()) == others)
  let reply = try JSONDecoder().decode(JSONValue.self, from: Data(try #require(lines.first).utf8))
  let params = try #require(reply["params"])
  #expect(reply["id"] == .integer(42))
  #expect(params["_meta"]?["codex_approval_kind"] == nil)
  #expect(params["_meta"]?["persist"] == .array([.string("session")]))
  #expect(params["requestedSchema"]?["title"] == .string("Computer Use"))
  #expect(params["message"]?.string == "com.apple.Preview\nAllow Computer Use to use \"Preview\"?\nExample risk warning")
}

@Test func storageIsTheDataFoldersVolume() throws {
  let storage = try machineStorage(FileManager.default.temporaryDirectory)
  #expect(storage.capacityBytes > 0 && storage.availableBytes >= 0 && storage.availableBytes <= storage.capacityBytes)
}

@Test func harnessModelListsAreNewestFirstWithDefaultOnTop() {
  let listed = [("default", "Default (recommended)"), ("claude-opus-4-5-20251101", "Opus 4.5"), ("gpt-6", "GPT-6"),
                ("opus", "Opus 5.5"), ("claude-fable-5-2[1m]", "Fable 5.2"), ("gpt-6.2-sol", "GPT-6.2 Sol"), ("gpt-6.1", "GPT-6.1")]
  let ordered = ModelOrder.newestFirst(listed.map { SessionOption(id: $0.0, name: $0.1) })
  #expect(ordered.map(\.id) == ["default", "gpt-6.2-sol", "gpt-6.1", "gpt-6", "opus", "claude-fable-5-2[1m]", "claude-opus-4-5-20251101"])
}
