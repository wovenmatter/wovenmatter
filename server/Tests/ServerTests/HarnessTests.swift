import Foundation
import Testing
import WovenProtocol
@testable import WovenServerKit

@Test
func harnessUpdatesCompareTheInstalledCLIWithItsPublishedPackage() throws {
  let packages: [RuntimeKind: String] = [
    .codex: "@openai/codex", .claudeCode: "@anthropic-ai/claude-code", .openCode: "@opencode/cli",
    .grokBuild: "@xai-official/grok", .piDurable: "@earendil-works/pi-durable"
  ]
  for (kind, package) in packages {
    #expect(Harness.named(kind)?.latestPackage == package)
  }
  for (kind, output) in [(RuntimeKind.codex, "codex-cli 0.9.4"), (.claudeCode, "0.9.4 (Claude Code)")] {
    var status = RuntimeStatus(runtime: kind, name: kind.rawValue, installed: true, version: versionNumber(output))
    #expect(status.version == "0.9.4")
    status.latestVersion = "0.10.0"
    #expect(status.updateAvailable)
    status.version = "0.10.0"
    #expect(!status.updateAvailable)
  }
}

@Test
func aTimedOutRuntimeKeepsItsLastVersionWithoutOfferingAnUpdateFromStaleData() throws {
  var status = RuntimeStatus(runtime: .codex, name: "Codex", installed: true, version: "1.0", latestVersion: "1.1")
  #expect(status.updateAvailable)
  status.statusTimedOut = true
  let received = try Wire.decoder.decode(RuntimeStatus.self, from: Wire.encoder.encode(status))
  #expect(received.version == "1.0")
  #expect(received.statusTimedOut == true)
  #expect(!received.updateAvailable)
}

/// A stand-in npm: `view` names version 1.0.0, `install` writes the adapter
/// package with a command that, like codex-acp, runs the CLI it drives on
/// ACP's initialize and answers as that version only when the CLI ran.
private let fakeNPM = """
import { mkdirSync, readFileSync, writeFileSync, chmodSync } from 'node:fs';
import { join } from 'node:path';
const args = process.argv.slice(2);
if (args[0] === 'view') { console.log('1.0.0'); process.exit(0); }
const prefix = args[args.indexOf('--prefix') + 1];
const [name] = Object.keys(JSON.parse(readFileSync(join(prefix, 'package.json'), 'utf8')).dependencies);
const folder = join(prefix, 'node_modules', name);
mkdirSync(folder, { recursive: true });
writeFileSync(join(folder, 'package.json'), JSON.stringify({ name, version: '1.0.0' }));
mkdirSync(join(prefix, 'node_modules', '.bin'), { recursive: true });
const bin = join(prefix, 'node_modules', '.bin', 'codex-acp');
writeFileSync(bin, `const { spawnSync } = require('node:child_process');
process.stdin.once('data', () => {
  const cli = spawnSync(process.env.CODEX_PATH, ['--version'], { encoding: 'utf8' });
  if (cli.status !== 0) process.stderr.write(cli.stderr);
  process.stdout.write(JSON.stringify(cli.status === 0
    ? { jsonrpc: '2.0', id: 1, result: { protocolVersion: 1, agentInfo: { version: '1.0.0' } } }
    : { jsonrpc: '2.0', id: 1, error: { code: -32603, message: 'Internal error' } }) + '\\\\n');
});`);
chmodSync(bin, 0o755);
"""

@Test(.enabled(if: Resources.node != nil))
func aFreshDataFolderInstallsTheAdapterForAPresentCLIWithoutTouchingTheCLI() async throws {
  let folder = FileManager.default.temporaryDirectory.appendingPathComponent("woven-harness-\(UUID().uuidString)")
  defer { try? FileManager.default.removeItem(at: folder) }
  let bin = folder.appendingPathComponent("bin", isDirectory: true)
  try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
  let calls = folder.appendingPathComponent("calls")
  // Like a version manager's wrapper (mise), the CLI refuses to run without the
  // person's own HOME, and while `untrusted` is there.
  let home = try #require(ProcessInfo.processInfo.environment["HOME"])
  let untrusted = folder.appendingPathComponent("untrusted")
  try Data().write(to: untrusted)
  let codex = bin.appendingPathComponent("codex")
  try """
    #!/bin/sh
    echo "$*" >> '\(calls.path)'
    if [ "$HOME" != '\(home)' ] || [ -e '\(untrusted.path)' ]; then echo "mise ERROR Config files are not trusted." >&2; exit 1; fi
    echo codex-cli 1.2.3

    """.write(to: codex, atomically: true, encoding: .utf8)
  try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: codex.path)
  let npm = folder.appendingPathComponent("npm.mjs")
  try fakeNPM.write(to: npm, atomically: true, encoding: .utf8)

  let runtime = acpHarness(.codex, dataFolder: folder.appendingPathComponent("data"), cliVariable: "CODEX_PATH",
                           npm: [Resources.node!, npm.path], findCLI: { $0 == "codex" ? codex.path : nil }) { _ in false }
  // Listed at once because the CLI is here; the adapter install starts on its own,
  // and its refusal says why, in the CLI's own words.
  let first = await runtime.status()
  #expect(first.installed)
  var status = first
  var deadline = ContinuousClock.now + .seconds(60)
  while status.detail == nil && ContinuousClock.now < deadline {
    try await Task.sleep(for: .milliseconds(200))
    status = await runtime.status()
  }
  #expect(!status.isReady && status.detail?.contains("mise ERROR Config files are not trusted.") == true, "\(status.detail ?? "")")

  // Once the CLI runs, installing again (the agent page's Retry) clears the refusal.
  try FileManager.default.removeItem(at: untrusted)
  try await runtime.install()
  status = await runtime.status()
  deadline = ContinuousClock.now + .seconds(60)
  while status.adapterInstalled != true && ContinuousClock.now < deadline {
    try await Task.sleep(for: .milliseconds(200))
    status = await runtime.status()
  }
  #expect(status.version == "1.2.3")
  #expect(status.isReady && !status.installingAdapter && status.detail == nil, "\(status.detail ?? "")")
  #expect(status.adapterVersion == "1.0.0")
  let ran = (try? String(contentsOf: calls, encoding: .utf8)) ?? ""
  #expect(!ran.contains("update"))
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
  let adapter = bin.appendingPathComponent("codex-acp")
  try """
    #!/usr/bin/env node
    const { spawnSync } = require('node:child_process');
    const child = spawnSync(process.env.CODEX_PATH, ['app-server', '-c', 'test setting'], { stdio: ['inherit', 'pipe', 'inherit'] });
    if (child.stdout) process.stdout.write(child.stdout);
    process.exitCode = child.status ?? 1;
    """.write(to: adapter, atomically: true, encoding: .utf8)
  try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: adapter.path)
  let runtime = acpHarness(.codex, dataFolder: folder, cliVariable: "CODEX_PATH", findCLI: { _ in cli.path }) { _ in false }
  let tools = ToolKeys(socketPath: "").access(.session("chat"))
  let profile = try await runtime.profile(RuntimeStart(sessionID: "chat", directory: folder.path, nativeHandle: nil, tools: tools))
  var environment = profile.environment
  let launcher = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
    .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("harnesses/codex-app-server.sh")
  #if os(macOS)
  #expect(environment["CODEX_PATH"] == Resources.harnesses.appendingPathComponent("codex-app-server.sh").path)
  #expect(profile.tools?.instructions.contains("cua_repl") == true)
  // The bundled Node is available even when launchd's PATH has no node.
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
