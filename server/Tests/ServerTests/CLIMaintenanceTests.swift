import Foundation
import Synchronization
import Testing
import WovenProtocol
import WovenServerCore
@testable import WovenServerKit

/// A person's home and package managers in a temporary folder, with stand-ins
/// for the network, the updaters and the running programs.
private final class Fixture: Sendable {
  struct State {
    var found: [String: String] = [:]
    /// What each executable's `--version` prints; nil fails.
    var versions: [String: String] = [:]
    var pages: [String: String] = [:]
    var programs: [RunningProgram]? = []
    var ran: [[String]] = []
    var environments: [[String: String]] = []
    var updater: (@Sendable () -> (status: Int32, output: String))?
    var help = "codex app-server stream-json agent stdio --standalone"
  }

  let root: String
  var home: String { root + "/home" }
  var brew: String { root + "/brew" }
  let state = Mutex(State())
  let updates: CLIUpdates

  init() throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("woven-cli-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: folder.appendingPathComponent("home"), withIntermediateDirectories: true)
    root = try #require(CLIInstallation.real(folder.path))
    updates = CLIUpdates(folder: folder.appendingPathComponent("shared/updates"))
  }

  deinit { try? FileManager.default.removeItem(atPath: root) }

  @discardableResult
  func file(_ path: String, _ text: String = "#!/bin/sh\n") throws -> String {
    try FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
    try text.write(toFile: path, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: path)
    return path
  }

  @discardableResult
  func link(_ path: String, to target: String) throws -> String {
    try FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
    try? FileManager.default.removeItem(atPath: path)
    try FileManager.default.createSymbolicLink(atPath: path, withDestinationPath: target)
    return path
  }

  func npm(_ prefix: String, _ package: String, _ command: String, tool: Bool = true) throws -> String {
    let folder = "\(prefix)/lib/node_modules/\(package)"
    try file(folder + "/package.json", #"{"name":"\#(package)"}"#)
    if tool { try file(prefix + "/bin/npm") }
    return try link("\(prefix)/bin/\(command)", to: try file("\(folder)/bin/\(command).js"))
  }

  func cask(_ name: String, _ version: String, _ command: String, tap: String = "homebrew/cask") throws -> String {
    try file(brew + "/bin/brew")
    try file("\(brew)/Caskroom/\(name)/.metadata/INSTALL_RECEIPT.json", #"{"source":{"tap":"\#(tap)"}}"#)
    return try link("\(brew)/bin/\(command)", to: try file("\(brew)/Caskroom/\(name)/\(version)/\(command)"))
  }

  func codexStandalone(_ version: String) throws -> String {
    let releases = home + "/.codex/packages/standalone"
    try file("\(releases)/releases/\(version)/bin/codex")
    try link(releases + "/current", to: "\(releases)/releases/\(version)")
    return try link(home + "/.local/bin/codex", to: releases + "/current/bin/codex")
  }

  func read(_ kind: RuntimeKind, _ path: String, _ environment: [String: String] = [:]) throws -> CLIInstallation {
    CLIInstallation.read(try #require(Harness.named(kind)), at: path, home: home,
                         environment: ["PATH": "/usr/bin:/bin"].merging(environment) { $1 })
  }

  func select(_ command: String, _ path: String?, version: String?) {
    state.withLock { state in
      state.found[command] = path
      if let path { state.versions[path] = version }
    }
  }

  var maintenance: CLIMaintenance {
    var maintenance = CLIMaintenance()
    maintenance.home = home
    maintenance.environment = ["PATH": "/usr/bin:/bin"]
    maintenance.updates = updates
    maintenance.patience = .milliseconds(200)
    maintenance.find = { command in self.state.withLock { $0.found[command] } }
    maintenance.fetch = { url in self.state.withLock { $0.pages[url.absoluteString].map { Data($0.utf8) } } }
    maintenance.programs = { self.state.withLock { $0.programs } }
    maintenance.run = { executable, arguments, environment, _ in
      if arguments == ["--version"] {
        return self.state.withLock { $0.versions[executable] }.map { (0, $0) } ?? (127, "cannot run")
      }
      if arguments.last == "--help" { return (0, self.state.withLock { $0.help }) }
      self.state.withLock { $0.ran.append([executable] + arguments); $0.environments.append(environment) }
      return self.state.withLock { $0.updater }?() ?? (0, "")
    }
    return maintenance
  }

  var ran: [[String]] { state.withLock { $0.ran } }
}

private func harness(_ kind: RuntimeKind) throws -> Harness { try #require(Harness.named(kind)) }

@Test func prereleasesCompareWithTheirReleasesAndEachOther() {
  let ascending = ["0.180.0", "0.181.0-alpha.2", "0.181.0-alpha.34", "0.181.0-alpha.beta", "0.181.0-beta", "0.181.0", "0.181.1"]
  for (index, older) in ascending.enumerated() {
    #expect(!RuntimeStatus.isNewer(older, than: older))
    for newer in ascending.dropFirst(index + 1) {
      #expect(RuntimeStatus.isNewer(newer, than: older) && !RuntimeStatus.isNewer(older, than: newer), "\(older) < \(newer)")
    }
  }
  #expect(!RuntimeStatus.isNewer("2.0", than: "2.0.0") && !RuntimeStatus.isNewer("2.0.0+a", than: "2.0.0"))
  #expect(versionNumber("codex-cli 0.181.0-alpha.34\n") == "0.181.0-alpha.34")
  #expect(versionNumber("grok 1.0.122 (6601fc1d2a9d) [stable]") == "1.0.122")
  #expect(versionNumber("opencode v2.7.0") == "2.7.0" && versionNumber("2.1.358 (Claude Code)") == "2.1.358")
}

@Test func anOldPeersStatusAndInstallRequestStillRead() throws {
  let old = #"{"runtime":"codex","name":"Codex","installed":true,"installingAdapter":false,"accounts":[],"version":"1.0"}"#
  let status = try JSONDecoder().decode(RuntimeStatus.self, from: Data(old.utf8))
  #expect(status.installation == nil && status.incompatible == nil && status.isReady)
  let request = try JSONDecoder().decode(InstallRuntime.self, from: Data(#"{"runtime":"codex"}"#.utf8))
  #expect(request.intent == nil && request.installation == nil)
  let later = #"{"owner":"portage","path":"/a","canUpdate":false,"others":[]}"#
  #expect(try JSONDecoder().decode(RuntimeInstallation.self, from: Data(later.utf8)).owner.rawValue == "portage")
}

@Test func theVendorsOwnInstallationsUpdateWithTheirOwnUpdaterByPath() throws {
  let fixture = try Fixture()
  let codex = try fixture.read(.codex, fixture.codexStandalone("0.180.0"))
  #expect(codex.owner == .vendor && codex.keepsRunningFiles)
  #expect(codex.updater?.executable == fixture.home + "/.local/bin/codex" && codex.updater?.arguments == ["update"])
  // Its installer makes its link where this one is, and asks nothing.
  #expect(codex.updater?.environment == ["CODEX_NON_INTERACTIVE": "1", "CODEX_INSTALL_DIR": fixture.home + "/.local/bin"])
  // The same files under another Codex home are not this environment's installation.
  #expect(try fixture.read(.codex, fixture.home + "/.local/bin/codex", ["CODEX_HOME": fixture.root + "/other"]).owner == .unknown)

  let versions = fixture.home + "/.local/share/claude/versions"
  let claude = try fixture.read(.claudeCode, fixture.link(fixture.home + "/.local/bin/claude", to: fixture.file(versions + "/2.1.358")))
  #expect(claude.owner == .vendor && claude.updater?.arguments == ["update"])

  let grokPath = try fixture.link(fixture.home + "/.grok/bin/grok", to: fixture.file(fixture.home + "/.grok/downloads/grok-1.0.122"))
  try fixture.file(fixture.home + "/.grok/config.toml", "[cli]\ninstaller = \"internal\"\nchannel = \"alpha\"\n")
  #expect(try fixture.read(.grokBuild, grokPath).updater?.executable == grokPath)
  // `grok update` follows its settings, so a record of another installer makes it ambiguous.
  try fixture.file(fixture.home + "/.grok/config.toml", "[other]\ninstaller = \"internal\"\n[cli]\ninstaller = \"npm\"\n")
  let ambiguous = try fixture.read(.grokBuild, grokPath)
  #expect(ambiguous.owner == .unknown && ambiguous.updater == nil && ambiguous.guidance?.contains("npm") == true)

  // OpenCode is told which installation to update, rather than left to detect one.
  let openCode = try fixture.read(.openCode, fixture.file(fixture.home + "/.opencode/bin/opencode"))
  #expect(openCode.updater?.arguments == ["upgrade", "--method", "curl"])
}

@Test func homebrewAndNpmInstallationsUpdateOnlyThemselves() throws {
  let fixture = try Fixture()
  let claude = try fixture.read(.claudeCode, fixture.cask("claude-code@latest", "2.1.358", "claude"))
  #expect(claude.report.owner == .homebrew && claude.report.package == "claude-code@latest" && !claude.keepsRunningFiles)
  #expect(claude.updater?.executable == fixture.brew + "/bin/brew")
  #expect(claude.updater?.arguments == ["upgrade", "--cask", "claude-code@latest"])
  #expect(claude.root == fixture.brew + "/Caskroom/claude-code@latest")

  // A formula that holds an npm package is Homebrew's, not npm's.
  let keg = fixture.brew + "/Cellar/opencode/2.5.1_1"
  try fixture.file(keg + "/INSTALL_RECEIPT.json", #"{"source":{"tap":"someone/tap"}}"#)
  try fixture.file(keg + "/libexec/lib/node_modules/@opencode/cli/package.json", #"{"name":"@opencode/cli"}"#)
  let formula = try fixture.link(fixture.brew + "/bin/opencode",
                                 to: fixture.file(keg + "/libexec/lib/node_modules/@opencode/cli/bin/opencode.exe"))
  let openCode = try fixture.read(.openCode, formula)
  #expect(openCode.updater?.arguments == ["upgrade", "--formula", "someone/tap/opencode"] && openCode.homebrewVersion == "2.5.1")

  let prefix = fixture.root + "/node"
  let codex = try fixture.read(.codex, fixture.npm(prefix, "@openai/codex", "codex"))
  #expect(codex.report.owner == .npm && codex.root == prefix + "/lib/node_modules/@openai/codex")
  #expect(codex.updater?.executable == prefix + "/bin/npm")
  #expect(codex.updater?.arguments == ["install", "--global", "--prefix", prefix, "@openai/codex@latest"])
  #expect(codex.updater?.environment["PATH"]?.hasPrefix(prefix + "/bin:") == true)

  // Without brew beside it there is nothing safe to run.
  try FileManager.default.removeItem(atPath: fixture.brew + "/bin/brew")
  let orphan = try fixture.read(.claudeCode, fixture.brew + "/bin/claude")
  #expect(orphan.updater == nil && orphan.guidance?.contains("brew upgrade --cask claude-code@latest") == true)
}

@Test func whatCannotBeProvenIsLeftAloneWithGuidance() throws {
  let fixture = try Fixture()
  let wrapper = try fixture.read(.codex, fixture.file(fixture.root + "/bin/codex"))
  #expect(wrapper.owner == .unknown && wrapper.updater == nil && wrapper.root == nil && !wrapper.report.canUpdate)
  #expect(wrapper.guidance?.contains(fixture.root + "/bin/codex") == true)
  let mise = try fixture.read(.codex, fixture.npm(fixture.root + "/mise/installs/npm-codex/1", "@openai/codex", "codex"))
  #expect(mise.owner == .unknown && mise.guidance?.contains("mise") == true)
  let package = try fixture.read(.openCode, fixture.npm(fixture.root + "/node", "opencode-ai", "opencode"))
  #expect(package.updater == nil && package.guidance?.contains("opencode-ai@latest") == true)
  // In a project's own node_modules, or linked from elsewhere, it is not npm's global one.
  let prefix = fixture.root + "/linked"
  let linked = try fixture.npm(prefix, "@openai/codex", "codex")
  let elsewhere = try fixture.link(fixture.root + "/bin/codex", to: try #require(CLIInstallation.real(linked)))
  try FileManager.default.removeItem(atPath: linked)
  #expect(try fixture.read(.codex, elsewhere).updater == nil)
}

@Test func competingInstallationsNeverShareAnUpdater() async throws {
  let fixture = try Fixture()
  let prefix = fixture.root + "/node"
  let npm = try fixture.npm(prefix, "@openai/codex", "codex"), brew = try fixture.cask("codex", "0.180.0", "codex")
  let path = ["PATH": "\(fixture.brew)/bin:\(prefix)/bin:/usr/bin"]
  let selected = try fixture.read(.codex, npm, path)
  #expect(selected.path == npm && selected.updater?.executable == prefix + "/bin/npm" && selected.others.contains(brew))
  #expect(try fixture.read(.codex, brew, path).updater?.executable == fixture.brew + "/bin/brew")

  // The page showed Homebrew's, and the machine runs npm's now: neither is touched.
  fixture.select("codex", npm, version: "0.170.0")
  await #expect(throws: ProtocolError.self) {
    try await fixture.maintenance.update(harness(.codex), RuntimeInstall(intent: .update, installation: brew))
  }
  #expect(fixture.ran.isEmpty)
  try await fixture.maintenance.update(harness(.codex), RuntimeInstall(intent: .update, installation: npm))
  #expect(fixture.ran.map(\.first) == [prefix + "/bin/npm"])
}

@Test func theNewestReleaseComesFromTheInstallationsOwnChannel() async throws {
  let fixture = try Fixture()
  fixture.state.withLock {
    $0.pages = ["https://releases.openai.com/codex/channels/latest": #"{"tag_name":"rust-v0.180.0","assets":[]}"#,
                "https://registry.npmjs.org/@openai/codex/latest": #"{"version":"0.179.0"}"#,
                "https://formulae.brew.sh/api/cask/codex.json": #"{"version":"0.178.0"}"#,
                "https://downloads.claude.ai/claude-code-releases/latest": "2.1.358\n",
                "https://downloads.claude.ai/claude-code-releases/stable": "2.1.352",
                "https://x.ai/cli/stable": "1.0.122", "https://x.ai/cli/alpha": "<Error>NoSuchKey</Error>"]
  }
  let maintenance = fixture.maintenance
  func newest(_ kind: RuntimeKind, _ path: String, _ installed: String?) async throws -> String? {
    await maintenance.newestRelease(try harness(kind), try fixture.read(kind, path), installed: installed)
  }
  let codex = try fixture.codexStandalone("0.170.0")
  #expect(try await newest(.codex, codex, "0.170.0") == "0.180.0")
  // No channel it follows says what comes after a prerelease installed by hand, or an unreadable version.
  #expect(try await newest(.codex, codex, "0.181.0-alpha.3") == nil)
  #expect(try await newest(.codex, codex, nil) == nil)
  let npm = try fixture.npm(fixture.root + "/node", "@openai/codex", "codex")
  #expect(try await newest(.codex, npm, "0.170.0") == "0.179.0")
  #expect(try await newest(.codex, npm, "0.181.0-alpha.3") == nil)
  let cask = try fixture.cask("codex", "0.170.0", "codex")
  #expect(try await newest(.codex, cask, "0.170.0") == "0.178.0")
  #expect(try await newest(.codex, cask, "0.171.0") == nil)
  #expect(try await newest(.codex, fixture.cask("codex", "0.170.0", "codex", tap: "someone/tap"), "0.170.0") == nil)
  #expect(try await newest(.codex, fixture.file(fixture.root + "/bin/codex"), "0.170.0") == nil)

  let claude = try fixture.link(fixture.home + "/.local/bin/claude",
                                to: fixture.file(fixture.home + "/.local/share/claude/versions/2.1.340"))
  #expect(try await newest(.claudeCode, claude, "2.1.340") == "2.1.358")
  try fixture.file(fixture.home + "/.claude/settings.json", #"{"autoUpdatesChannel":"stable"}"#)
  #expect(try await newest(.claudeCode, claude, "2.1.340") == "2.1.352")
  try fixture.file(fixture.home + "/.claude/settings.json", #"{"autoUpdatesChannel":"nightly"}"#)
  #expect(try await newest(.claudeCode, claude, "2.1.340") == nil)

  // npm's Claude Code follows the same setting, in what it updates to and what it is compared with.
  let npmClaude = try fixture.npm(fixture.root + "/node", "@anthropic-ai/claude-code", "claude")
  #expect(try fixture.read(.claudeCode, npmClaude).updater == nil)
  try fixture.file(fixture.home + "/.claude/settings.json", #"{"autoUpdatesChannel":"stable"}"#)
  #expect(try fixture.read(.claudeCode, npmClaude).updater?.arguments.last == "@anthropic-ai/claude-code@stable")
  fixture.state.withLock { $0.pages["https://registry.npmjs.org/@anthropic-ai/claude-code/stable"] = #"{"version":"2.1.351"}"# }
  #expect(try await newest(.claudeCode, npmClaude, "2.1.340") == "2.1.351")

  let grok = try fixture.link(fixture.home + "/.grok/bin/grok", to: fixture.file(fixture.home + "/.grok/downloads/grok-1"))
  #expect(try await newest(.grokBuild, grok, "1.0.1") == "1.0.122")
  try fixture.file(fixture.home + "/.grok/config.toml", "[cli]\nchannel = \"alpha\"\n")
  #expect(try await newest(.grokBuild, grok, "1.0.1") == nil)
}

@Test func anUpdateIsJudgedByWhatTheMachineRunsAfterwards() async throws {
  let fixture = try Fixture()
  let npm = try fixture.npm(fixture.root + "/node", "@openai/codex", "codex")
  let codex = try harness(.codex), update = RuntimeInstall(intent: .update)
  let maintenance = fixture.maintenance
  func run(_ output: String = "done", status: Int32 = 0, _ change: @escaping @Sendable (inout Fixture.State) -> Void = { _ in }) async -> String? {
    fixture.select("codex", npm, version: "codex-cli 1.0.0")
    fixture.state.withLock { $0.updater = { [unowned fixture] in
      fixture.state.withLock { change(&$0) }
      return (status, output)
    } }
    do { try await maintenance.update(codex, update) } catch { return "\(error)" }
    return nil
  }
  // The registry can't be reached: an unchanged version proves nothing either way.
  #expect(await run() == nil)
  fixture.state.withLock { $0.pages["https://registry.npmjs.org/@openai/codex/latest"] = #"{"version":"1.1.0"}"# }
  #expect(await run { $0.versions[npm] = "codex-cli 1.1.0" } == nil)
  // It ended well and changed nothing, with a newer release out.
  let unchanged = await run("already installed")
  #expect(unchanged?.contains("still on 1.0.0, and 1.1.0 is out") == true && unchanged?.contains("already installed") == true)
  fixture.state.withLock { $0.pages["https://registry.npmjs.org/@openai/codex/latest"] = #"{"version":"1.0.0"}"# }
  #expect(await run() == nil)
  #expect(await run { $0.versions[npm] = nil }?.contains("does not run now") == true)
  #expect(await run { $0.found["codex"] = nil }?.contains("does not run now") == true)
  #expect(await run("EACCES", status: 243)?.contains("Codex is on 1.0.0") == true)
  let brew = try fixture.cask("codex", "1.1.0", "codex")
  #expect(await run { $0.found["codex"] = brew; $0.versions[brew] = "1.1.0" }?.contains("another Codex, at \(brew)") == true)
  #expect(!fixture.updates.isUpdating("codex"))
}

@Test func installingNeverUpdatesAndUpdatingNeverInstalls() async throws {
  let fixture = try Fixture()
  let codex = try harness(.codex), maintenance = fixture.maintenance
  await #expect(throws: ProtocolError.self) { try await maintenance.change(codex, RuntimeInstall(intent: .update)) }
  let path = try fixture.codexStandalone("1.0.0")
  fixture.select("codex", path, version: "1.0.0")
  try await maintenance.change(codex, RuntimeInstall(intent: .install))
  #expect(fixture.ran.isEmpty)
  try await maintenance.change(codex, RuntimeInstall())
  #expect(fixture.ran == [[path, "update"]])

  fixture.select("codex", nil, version: nil)
  fixture.state.withLock { $0.updater = { [unowned fixture] in
    fixture.select("codex", path, version: "1.0.0")
    return (0, "")
  } }
  try await maintenance.change(codex, RuntimeInstall(intent: .install))
  #expect(fixture.ran.last == ["/bin/sh", "-c", try #require(codex.install?.command)])
  // A prerelease on no known channel is not moved back to the released line.
  let runs = fixture.ran.count
  fixture.select("codex", path, version: "codex-cli 1.1.0-alpha.2")
  await #expect(throws: ProtocolError.self) { try await maintenance.change(codex, RuntimeInstall(intent: .update)) }
  #expect(fixture.ran.count == runs)
  // An installation nobody can vouch for is refused with its guidance, not run.
  let count = fixture.ran.count
  fixture.select("codex", try fixture.file(fixture.root + "/bin/codex"), version: "1.0.0")
  let refused = await #expect(throws: ProtocolError.self) { try await maintenance.change(codex, RuntimeInstall(intent: .update)) }
  #expect(refused?.message.contains("leaves it alone") == true && fixture.ran.count == count)
}

@Test func whatStillRunsTheCLIHoldsOffItsUpdate() async throws {
  let fixture = try Fixture()
  let claude = try harness(.claudeCode), maintenance = fixture.maintenance, me = getpid()
  let npm = try fixture.npm(fixture.root + "/node", "@anthropic-ai/claude-code", "claude")
  let file = try #require(CLIInstallation.real(npm))
  fixture.select("claude", npm, version: "2.0.0")
  func refusal(_ programs: [RunningProgram]?, release: Int = 0) async -> String? {
    fixture.state.withLock { $0.programs = programs; $0.ran = [] }
    do { try await maintenance.update(claude, RuntimeInstall(intent: .update, release: { release })) } catch {
      #expect(fixture.ran.isEmpty)
      return "\(error)"
    }
    return nil
  }
  #expect(await refusal([], release: 2)?.contains("2 chats") == true)
  // Pi Durable's or channels' request: a grandchild of this server.
  let request = [RunningProgram(pid: 900_001, parent: me, path: "/usr/bin/node"), RunningProgram(pid: 900_002, parent: 900_001, path: file)]
  #expect(await refusal(request)?.contains("Pi Durable, channels") == true)
  let terminal = [RunningProgram(pid: 900_003, parent: 1, path: file)]
  #expect(await refusal(terminal)?.contains("process 900003") == true)
  #expect(await refusal(nil)?.contains("could not see") == true)
  #expect(await refusal([RunningProgram(pid: 900_004, parent: 1, path: fixture.root + "/other/claude")]) == nil)

  // The vendor's installer leaves what runs in place, so only this server's own use waits.
  let native = try fixture.link(fixture.home + "/.local/bin/claude", to: fixture.file(fixture.home + "/.local/share/claude/versions/2.0.0"))
  let running = try #require(CLIInstallation.real(native))
  fixture.select("claude", native, version: "2.0.0")
  #expect(await refusal([RunningProgram(pid: 900_003, parent: 1, path: running)]) == nil)
  #expect(await refusal([RunningProgram(pid: 900_002, parent: me, path: running)]) != nil)
}

@Test(.timeLimit(.minutes(1)))
func oneUpdateAtATimeHoldsEveryNewStartOnTheMachine() async throws {
  let fixture = try Fixture()
  let hold = try fixture.updates.begin("claude", name: "Claude Code")
  // Another server on this machine reads the same folder.
  let other = CLIUpdates(folder: fixture.updates.folder)
  #expect(other.isUpdating("claude") && !other.isUpdating("codex"))
  let refused = #expect(throws: ProtocolError.self) { try other.begin("claude", name: "Claude Code") }
  #expect(refused?.code == .busy)
  let started = Mutex(false)
  let start = Task {
    try await other.ready("claude")
    started.withLock { $0 = true }
  }
  try await Task.sleep(for: .milliseconds(400))
  #expect(!started.withLock { $0 })
  hold.end()
  try await start.value
  try other.begin("claude", name: "Claude Code").end()

  // A mark left by a server that died holds nothing.
  let dead = Process()
  dead.executableURL = URL(fileURLWithPath: "/usr/bin/true")
  try dead.run()
  dead.waitUntilExit()
  try "\(dead.processIdentifier)\n".write(to: fixture.updates.folder.appendingPathComponent("claude.updating"), atomically: true, encoding: .utf8)
  #expect(!other.isUpdating("claude"))
}

@Test(.timeLimit(.minutes(1)))
func runningProgramsAreSeenByTheFileTheyRun() async throws {
  let fixture = try Fixture()
  let copy = fixture.root + "/tool/sleeper"
  try FileManager.default.createDirectory(atPath: fixture.root + "/tool", withIntermediateDirectories: true)
  try FileManager.default.copyItem(atPath: try #require(CLIInstallation.real("/bin/sleep")), toPath: copy)
  let child = Process()
  child.executableURL = URL(fileURLWithPath: copy)
  child.arguments = ["30"]
  // A multi-call `sleep` goes by the name it is started with.
  guard (try? child.run()) != nil else { return }
  defer { child.terminate() }
  try await Task.sleep(for: .milliseconds(200))
  guard child.isRunning else { return }
  let using = RunningProgram.using(fixture.root + "/tool", in: try #require(await RunningProgram.all()))
  #expect(using.ours.map(\.pid) == [child.processIdentifier] && using.others.isEmpty)
}

@Test func aCLIWithoutWhatWovenNeedsSaysSo() async throws {
  let fixture = try Fixture()
  let codex = try harness(.codex), path = try fixture.codexStandalone("0.1.0")
  var status = RuntimeStatus(runtime: .codex, name: "Codex", installed: true, version: "0.1.0")
  fixture.state.withLock { $0.help = "Codex CLI\nUsage: codex [OPTIONS] [PROMPT]" }
  await fixture.maintenance.describe(&status, codex, at: path)
  #expect(status.incompatible?.contains("app server") == true && status.installation?.owner == .vendor)
  // A new release is asked again, and no answer is no evidence.
  _ = try fixture.codexStandalone("0.2.0")
  fixture.state.withLock { $0.help = "" }
  await fixture.maintenance.describe(&status, codex, at: path)
  #expect(status.incompatible == nil)
}
