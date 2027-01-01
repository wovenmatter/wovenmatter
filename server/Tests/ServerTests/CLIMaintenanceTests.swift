import Foundation
import Synchronization
import Testing
import WovenProtocol
import WovenServerCore
@testable import WovenServerKit

/// What a test that starts what was found may start: these shell scripts of its
/// fixture and nothing else. What is found can be wrong, and this machine's own
/// npm would then change what the person has, so it is asked right before every start.
private struct StandIns: Sendable {
  struct Refused: Error { let reason: String }

  /// Each the file itself, with no link in its path.
  private let files: Set<String>

  init(_ files: [String], of fixture: Fixture) throws {
    for file in files where CLIInstallation.real(file) != file || !CLIInstallation.inside(file, fixture.root) {
      throw Refused(reason: "\(file) is not itself a file of the fixture")
    }
    self.files = Set(files)
  }

  /// Calls `start` only when `executable`, and the `node` it has `env` find, lead to one of these.
  func run<Result>(_ executable: String, _ environment: [String: String], start: () async -> Result) async throws -> Result {
    if try firstLine(executable) == "#!/usr/bin/env node" {
      let folders = environment["PATH"]?.split(separator: ":", omittingEmptySubsequences: false).map(String.init) ?? []
      let node = folders.map { $0 + "/node" }.first { FileManager.default.isExecutableFile(atPath: $0) }
      guard let node, folders.allSatisfy({ $0.hasPrefix("/") }) else { throw Refused(reason: "No certain node in \(folders)") }
      guard try firstLine(node) == "#!/bin/sh" else { throw Refused(reason: "\(node) is no shell script") }
    } else if try firstLine(executable) != "#!/bin/sh" { throw Refused(reason: "\(executable) is no shell script") }
    return await start()
  }

  private func firstLine(_ path: String) throws -> String {
    guard path.hasPrefix("/"), let file = CLIInstallation.real(path), files.contains(file) else { throw Refused(reason: "\(path) is no stand-in") }
    return String(try String(contentsOfFile: file, encoding: .utf8).prefix { $0 != "\n" })
  }
}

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
    var help = (status: Int32(0), output: "Usage: codex app-server stream-json agent stdio --stdio")
  }

  let root: String
  var home: String { root + "/home" }
  var brew: String { root + "/brew" }
  let state = Mutex(State())
  let updates: CLIUpdates

  init(in parent: String = FileManager.default.temporaryDirectory.path) throws {
    // A search path would take a folder with a colon in its name for two others.
    guard let parent = CLIInstallation.real(parent), !parent.contains(":") else { throw StandIns.Refused(reason: "No fixture can be in \(parent)") }
    let folder = URL(fileURLWithPath: parent).appendingPathComponent("woven-cli-\(UUID().uuidString)")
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

  /// As Homebrew leaves a cask: its files, its receipt and the link it made.
  func cask(_ name: String, _ version: String, _ command: String, tap: String = "homebrew/cask") throws -> String {
    try file(brew + "/bin/brew")
    try file("\(brew)/Caskroom/\(name)/.metadata/INSTALL_RECEIPT.json",
             #"{"source":{"tap":"\#(tap)","version":"\#(version)"},"uninstall_artifacts":[{"binary":["\#(command)"]},{"zap":[]}]}"#)
    return try link("\(brew)/bin/\(command)", to: try file("\(brew)/Caskroom/\(name)/\(version)/\(command)"))
  }

  /// As Homebrew leaves a formula, `file` in it being what its command leads to.
  func formula(_ name: String, _ version: String, _ command: String, tap: String = "homebrew/core", file path: String = "libexec/tool") throws -> String {
    let keg = "\(brew)/Cellar/\(name)/\(version)"
    try file(brew + "/bin/brew")
    try file(keg + "/INSTALL_RECEIPT.json", #"{"source":{"tap":"\#(tap)"}}"#)
    try link("\(keg)/bin/\(command)", to: try file("\(keg)/\(path)"))
    try link("\(brew)/opt/\(name)", to: keg)
    return try link("\(brew)/bin/\(command)", to: "\(keg)/bin/\(command)")
  }

  func claudeNative(_ version: String) throws -> String {
    try link(home + "/.local/bin/claude", to: try file(home + "/.local/share/claude/versions/\(version)"))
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
        return self.state.withLock { $0.versions[executable] }.map { (0, $0, "") } ?? (127, "", "cannot run")
      }
      return self.state.withLock { ($0.help.status, $0.help.output, "") }
    }
    maintenance.change = { _, executable, arguments, environment, _ in
      self.state.withLock { $0.ran.append([executable] + arguments); $0.environments.append(environment) }
      return self.state.withLock { $0.updater }?() ?? (0, "")
    }
    return maintenance
  }

  var ran: [[String]] { state.withLock { $0.ran } }

  /// The update a page asks for that shows what this machine runs now.
  func update(_ kind: RuntimeKind, release: @escaping @Sendable () async -> Int = { 0 }) throws -> RuntimeInstall {
    let harness = try #require(Harness.named(kind))
    let path = try #require(state.withLock { $0.found[harness.cliCommand ?? harness.command] })
    return RuntimeInstall(intent: .update, installation: try read(kind, path).report.identity, release: release)
  }

  func publish(_ version: String?, _ package: String = "@openai/codex") {
    state.withLock { $0.pages["https://registry.npmjs.org/\(package)/latest"] = version.map { #"{"version":"\#($0)"}"# } }
  }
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
  #expect(codex.owner == .vendor && codex.keepsRunningFiles && codex.channel == "latest")
  #expect(codex.updater?.executable == fixture.home + "/.local/bin/codex" && codex.updater?.arguments == ["update"])
  // Its installer makes its link where this one is, and asks nothing.
  #expect(codex.updater?.environment == ["CODEX_NON_INTERACTIVE": "1", "CODEX_INSTALL_DIR": fixture.home + "/.local/bin"])
  // The same files under another Codex home are not this environment's installation.
  #expect(try fixture.read(.codex, fixture.home + "/.local/bin/codex", ["CODEX_HOME": fixture.root + "/other"]).owner == .unknown)

  let claude = try fixture.read(.claudeCode, fixture.claudeNative("2.1.358"))
  #expect(claude.owner == .vendor && claude.updater?.arguments == ["update"])
  // Nothing says Claude Code's own updater leaves alone what runs.
  #expect(!claude.keepsRunningFiles)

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
  let package = "libexec/lib/node_modules/@opencode/cli"
  let formula = try fixture.formula("opencode", "2.5.1_1", "opencode", tap: "someone/tap", file: package + "/bin/opencode.exe")
  try fixture.file("\(fixture.brew)/Cellar/opencode/2.5.1_1/\(package)/package.json", #"{"name":"@opencode/cli"}"#)
  let openCode = try fixture.read(.openCode, formula)
  #expect(openCode.updater?.arguments == ["upgrade", "--formula", "someone/tap/opencode"] && openCode.homebrewVersion == "2.5.1")
  #expect(openCode.report.identity.channel == "someone/tap")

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

/// On Linux a command someone installed with the npm of an earlier release's
/// Node is found through the link the release makes to it, for an older Node
/// and for the same version. It is still npm's, where it is. The npm and Node
/// that release left there are never run: the account's own npm updates it, or the person does.
@Test(.timeLimit(.minutes(1)), arguments: ["22.1.0", "24.0.0"])
func aCommandInstalledWithAnEarlierReleasesNodeIsUpdatedWhereItIs(version: String) async throws {
  let fixture = try Fixture()
  let service = fixture.home + "/.local/share/woven-server", earlier = service + "/node/v\(version)"
  _ = try fixture.npm(earlier, "@openai/codex", "codex")
  // As the CLI prints it, from a file the update replaces.
  let package = earlier + "/lib/node_modules/@openai/codex"
  try fixture.file(package + "/bin/codex.js", "#!/bin/sh\necho \"codex-cli $(cat '\(package)/version')\"\n")
  try fixture.file(package + "/version", "1.0.0")
  // What that release left says so when it is run.
  let trap = fixture.root + "/trapped"
  for tool in ["npm", "npx", "node"] { try fixture.file("\(earlier)/bin/\(tool)", "#!/bin/sh\necho \(tool) >> '\(trap)'\nexit 1\n") }
  try fixture.file(service + "/release.next/node/bin/node", "#!/bin/sh\necho own node >> '\(trap)'\nexit 1\n")
  let linked = await ChildProcess.run("/bin/sh", ["-c", "set -eu\nroot='\(service)'\n\(LinuxInstall.commandsStep)\nmv \"$root/release.next\" \"$root/release\""])
  #expect(linked.status == 0, "\(linked.output)")
  let commands = service + "/release/commands", path = commands + "/codex"
  #expect(ChildProcess.find("codex", path: commands) == path && ChildProcess.find("node", path: commands) == commands + "/node")
  let before = try FileManager.default.contentsOfDirectory(atPath: commands).sorted()

  // Without an npm of the account's own it is the person's to move, even where the search path still names the earlier folder.
  let tools = fixture.root + "/person/bin"
  let environment = ["PATH": "\(earlier)/bin:\(tools):\(commands)", "WOVEN_RESOURCES": service + "/release/resources",
                     "WOVEN_NODE": service + "/release/node/bin/node"]
  let none = try fixture.read(.codex, path, environment)
  #expect(none.report.owner == .npm && none.updater == nil)
  #expect(none.guidance?.contains("npm install --global --prefix \(earlier) @openai/codex@latest") == true)
  // Nor does a link of the account's to the npm there count as its own.
  try fixture.link(tools + "/npm", to: earlier + "/bin/npm")
  #expect(try fixture.read(.codex, path, environment).updater == nil)

  // The account's own npm, with the Node beside it, really run.
  try FileManager.default.removeItem(atPath: tools + "/npm")
  try fixture.file(tools + "/node")
  let npm = try fixture.file(tools + "/npm", "#!/bin/sh\necho \"$(command -v node) $PATH\" > '\(fixture.root)/ran'\necho 1.1.0 > '\(package)/version'\n")
  let found = try fixture.read(.codex, path, environment)
  #expect(found.report.owner == .npm && found.path == path && found.root == package)
  #expect(found.updater?.executable == npm)
  #expect(found.updater?.arguments == ["install", "--global", "--prefix", earlier, "@openai/codex@latest"])
  // What would be asked of npm is only looked at: the stand-in is run without it.
  let standIns = try StandIns([npm, tools + "/node", package + "/bin/codex.js"], of: fixture), real = CLIMaintenance()
  var maintenance = fixture.maintenance
  maintenance.run = { executable, arguments, environment, timeout in
    do {
      return try await standIns.run(executable, environment) { await real.run(executable, arguments, environment, timeout) }
    } catch {
      Issue.record(error)
      return (126, "", "")
    }
  }
  maintenance.change = { hold, executable, arguments, environment, timeout in
    fixture.state.withLock { $0.ran.append([executable] + arguments) }
    do {
      return try await standIns.run(executable, environment) { await real.change(hold, executable, ["probe"], environment, timeout) }
    } catch {
      Issue.record(error)
      return (126, "")
    }
  }
  maintenance.environment = environment
  fixture.publish("1.1.0")
  fixture.select("codex", path, version: nil)
  try await maintenance.update(harness(.codex), RuntimeInstall(intent: .update, installation: found.report.identity))
  #expect(fixture.ran == [[npm, "install", "--global", "--prefix", earlier, "@openai/codex@latest"]])
  let ran = try String(contentsOfFile: fixture.root + "/ran", encoding: .utf8)
  #expect(ran.hasPrefix(tools + "/node ") && !ran.contains(service), "\(ran)")
  #expect(!FileManager.default.fileExists(atPath: trap))
  #expect(try FileManager.default.contentsOfDirectory(atPath: commands).sorted() == before)
  // What runs it was started by the link's name, on the release's Node.
  let running = RunningProgram(pid: 9, path: service + "/release/node/bin/node", arguments: ["node", path])
  #expect(running.runs(from: package) == true)

  // An updater that follows its own link is not run through Woven's.
  let standalone = try fixture.codexStandalone("1.0.0"), through = try fixture.link(commands + "/codex", to: standalone)
  let vendor = try fixture.read(.codex, through, environment)
  #expect(vendor.report.owner == .unknown && vendor.updater == nil && vendor.guidance?.contains("through a link") == true)
}

/// Every instance of Woven Matter on a Linux machine has such a folder. None of
/// their npm or Node is run, whichever instance updates and however it is reached.
@Test(.timeLimit(.minutes(1)))
func noInstancesRetiredNPMOrNodeIsEverRun() async throws {
  let fixture = try Fixture()
  let trap = fixture.root + "/trapped", ran = fixture.root + "/ran", shared = fixture.home + "/.local/share"
  // One in the usual place and one kept elsewhere behind a link.
  let kept = fixture.root + "/disk/woven"
  try FileManager.default.createDirectory(atPath: kept, withIntermediateDirectories: true)
  try fixture.link(shared + "/woven-server-kept", to: kept)
  let retired = [shared + "/woven-server", shared + "/woven-server-dev", shared + "/woven-server-kept"].map { $0 + "/node/v22.1.0/bin" }
  for folder in retired {
    for tool in ["npm", "node"] { try fixture.file("\(folder)/\(tool)", "#!/bin/sh\necho \(folder) \(tool) >> '\(trap)'\nexit 1\n") }
  }
  let good = fixture.root + "/good"
  try fixture.file(good + "/node", "#!/bin/sh\necho \"$@\" > '\(ran)'\n")
  let prefix = fixture.root + "/mine", path = try fixture.npm(prefix, "@openai/codex", "codex")
  func update(_ path: String, _ search: [String], resources: String?) async throws -> CLIInstallation {
    var environment = ["PATH": search.joined(separator: ":")]
    if let resources { environment["WOVEN_RESOURCES"] = resources + "/release/resources" }
    let found = try fixture.read(.codex, path, environment)
    guard let updater = found.updater else { return found }
    let owner = try #require(CLIInstallation.real(path)?.components(separatedBy: "/lib/node_modules/").first)
    #expect(updater.arguments == ["install", "--global", "--prefix", owner, "@openai/codex@latest"])
    try? FileManager.default.removeItem(atPath: ran)
    // The npm there now and the one good Node. None of it is asked to install anything.
    let standIns = try StandIns([prefix + "/bin/npm", good + "/npm", good + "/node"].filter(FileManager.default.fileExists), of: fixture)
    let result = try await standIns.run(updater.executable, updater.environment) {
      await ChildProcess.run(updater.executable, ["probe"], environment: updater.environment)
    }
    #expect(result.status == 0 && FileManager.default.fileExists(atPath: ran), "\(result)")
    return found
  }
  // A prefix of the person's own, with its npm, whose `node` is a link to each of the retired ones, or which names one in its first line.
  for folder in retired {
    try fixture.file(prefix + "/bin/npm", "#!/usr/bin/env node\n")
    try fixture.link(prefix + "/bin/node", to: folder + "/node")
    for resources in [nil, shared + "/woven-server", shared + "/woven-server-dev"] {
      let found = try await update(path, [prefix + "/bin", folder, good], resources: resources)
      #expect(found.updater?.executable == prefix + "/bin/npm")
      let bins = found.updater?.environment["PATH"]?.split(separator: ":").map(String.init) ?? []
      #expect(bins.contains(good) && !bins.contains(folder) && !bins.contains(prefix + "/bin"), "\(bins)")
    }
    try fixture.file(prefix + "/bin/npm", "#!\(folder)/node\n")
    let other = try fixture.file(good + "/npm", "#!/usr/bin/env node\n")
    #expect(try await update(path, [prefix + "/bin", folder, good], resources: nil).updater?.executable == other)
    try FileManager.default.removeItem(atPath: other)
    // And what is itself beside a retired Node, of this instance or another.
    let beside = try fixture.npm((folder as NSString).deletingLastPathComponent, "@openai/codex", "codex", tool: false)
    for resources in [nil, shared + "/woven-server"] {
      #expect(try await update(beside, [folder, good], resources: resources).updater == nil)
      let npm = try fixture.file(good + "/npm", "#!/usr/bin/env node\n")
      #expect(try await update(beside, [folder, good], resources: resources).updater?.executable == npm)
      try FileManager.default.removeItem(atPath: npm)
    }
  }
  #expect(!FileManager.default.fileExists(atPath: trap), "\((try? String(contentsOfFile: trap, encoding: .utf8)) ?? "")")
}

/// Whatever is found, by mistake or through a link, a test starts nothing of this machine's. Nothing is started here at all.
@Test func onlyAStandInIsEverStarted() async throws {
  // Another fixture is the rest of the machine, with its own npm.
  let fixture = try Fixture(), machine = try Fixture(), bin = fixture.root + "/bin", outside = machine.root + "/bin"
  let script = "#!/usr/bin/env node\n", search = ["PATH": bin]
  let npm = try fixture.file(bin + "/npm", script), node = try fixture.file(bin + "/node")
  for tool in ["npm", "node"] { try machine.file("\(outside)/\(tool)", tool == "npm" ? script : "#!/bin/sh\n") }
  let standIns = try StandIns([npm, node], of: fixture)
  func starts(_ executable: String, _ environment: [String: String]) async -> Bool {
    var started = false
    do { try await standIns.run(executable, environment) { started = true } } catch { #expect(error is StandIns.Refused && !started, "\(error)") }
    return started
  }
  #expect(await starts(npm, search))
  #expect(try await starts(fixture.link(fixture.root + "/linked/npm", to: npm), search))

  // Found where it should be, and leading out: itself, or its folder.
  let prefix = fixture.root + "/mine", codex = try fixture.npm(prefix, "@openai/codex", "codex", tool: false)
  try fixture.link(prefix + "/bin/npm", to: outside + "/npm")
  let found = try #require(try fixture.read(.codex, codex, search).updater)
  #expect(found.executable == prefix + "/bin/npm")
  #expect(await !starts(found.executable, found.environment))
  #expect(try await !starts(fixture.link(fixture.root + "/folder", to: outside) + "/npm", search))
  #expect(await !starts(outside + "/npm", search))
  // One of the fixture's own that is none of them, such as a trap, and a name for the search path.
  #expect(try await !starts(fixture.file(fixture.root + "/trap/npm"), search))
  #expect(await !starts("npm", search))
  // The `node` that `env` would find first is another, or can't be told.
  let linked = fixture.root + "/nodes"
  try fixture.link(linked + "/node", to: outside + "/node")
  for path in [outside + ":" + bin, linked + ":" + bin, fixture.root + "/none", "", ":" + bin, "bin:" + bin] {
    #expect(await !starts(npm, ["PATH": path]), "\(path)")
  }
  #expect(await !starts(npm, [:]))
  // Its first line names another program.
  try fixture.file(npm, "#!\(outside)/node\n")
  #expect(await !starts(npm, search))
  // One of them gives way to a link out, after it was allowed or before.
  try fixture.link(npm, to: outside + "/npm")
  #expect(await !starts(npm, search))
  #expect(throws: StandIns.Refused.self) { try StandIns([npm], of: fixture) }

  // A fixture whose folder a search path would take apart is never made, also behind a link.
  let split = machine.root + "/a:b"
  try FileManager.default.createDirectory(atPath: split, withIntermediateDirectories: true)
  for parent in [split, try machine.link(machine.root + "/ab", to: split)] {
    #expect(throws: StandIns.Refused.self) { try Fixture(in: parent) }
  }
  #expect(try FileManager.default.contentsOfDirectory(atPath: split).isEmpty)
}

/// A path in Homebrew's folders is no evidence that Homebrew installed the CLI there.
@Test func homebrewIsBelievedOnlyWithItsOwnRecordOfTheCommand() throws {
  let fixture = try Fixture()
  func owner(_ kind: RuntimeKind, _ path: String) throws -> CLIInstallation {
    let found = try fixture.read(kind, path)
    #expect((found.updater == nil) == (found.owner == .unknown) && (found.owner != .unknown || found.guidance?.contains("records") == true))
    return found
  }
  let cask = try fixture.cask("codex", "1.0", "codex"), receipt = fixture.brew + "/Caskroom/codex/.metadata/INSTALL_RECEIPT.json"
  #expect(try owner(.codex, cask).report.owner == .homebrew)
  for broken in [
    "", "{", "{}", #"{"source":{"tap":"homebrew/cask","version":"1.0"}}"#,
    // No tap, another release, another command, and another file under the command's name.
    #"{"source":{"version":"1.0"},"uninstall_artifacts":[{"binary":["codex"]}]}"#,
    #"{"source":{"tap":"homebrew/cask","version":"0.9"},"uninstall_artifacts":[{"binary":["codex"]}]}"#,
    #"{"source":{"tap":"homebrew/cask","version":"1.0"},"uninstall_artifacts":[{"binary":["codex",{"target":"other"}]}]}"#,
    #"{"source":{"tap":"homebrew/cask","version":"1.0"},"uninstall_artifacts":[{"binary":["wrapper",{"target":"codex"}]}]}"#,
  ] {
    try fixture.file(receipt, broken)
    #expect(try owner(.codex, cask).owner == .unknown, "\(broken)")
  }
  try FileManager.default.removeItem(atPath: receipt)
  #expect(try owner(.codex, cask).owner == .unknown)
  // The cask is there, but the command that is run is not the one it linked.
  let other = try fixture.cask("codex", "1.0", "codex")
  let file = try #require(CLIInstallation.real(other))
  try fixture.link(other, to: fixture.file(fixture.root + "/elsewhere/codex"))
  #expect(try owner(.codex, fixture.link(fixture.root + "/bin/codex", to: file)).owner == .unknown)

  // Homebrew's `grok` is another program, and Node's formula is not the CLI kept in it.
  #expect(try owner(.grokBuild, fixture.formula("grok", "1.0", "grok")).owner == .unknown)
  let build = try fixture.cask("grok-build", "1.0", "grok")
  #expect(try owner(.grokBuild, build).report.package == "grok-build")
  #expect(try owner(.codex, fixture.formula("node", "24.0", "codex", file: "lib/node_modules/@openai/codex/bin/codex.js")).owner == .unknown)

  let formula = try fixture.formula("opencode", "2.0", "opencode"), keg = fixture.brew + "/Cellar/opencode/2.0"
  #expect(try owner(.openCode, formula).report.owner == .homebrew)
  // Not the release Homebrew has in use, then no command of the keg's own, then no receipt.
  try fixture.link(fixture.brew + "/opt/opencode", to: fixture.brew + "/Cellar")
  #expect(try owner(.openCode, formula).owner == .unknown)
  _ = try fixture.formula("opencode", "2.0", "opencode")
  let direct = try fixture.link(formula, to: keg + "/libexec/tool")
  try FileManager.default.removeItem(atPath: keg + "/bin/opencode")
  #expect(try owner(.openCode, direct).owner == .unknown)
  _ = try fixture.formula("opencode", "2.0", "opencode")
  try FileManager.default.removeItem(atPath: keg + "/INSTALL_RECEIPT.json")
  #expect(try owner(.openCode, formula).owner == .unknown)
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
  fixture.publish("0.180.0")
  fixture.select("codex", brew, version: "0.170.0")
  let shown = try fixture.update(.codex)
  fixture.select("codex", npm, version: "0.170.0")
  await #expect(throws: ProtocolError.self) { try await fixture.maintenance.update(harness(.codex), shown) }
  #expect(fixture.ran.isEmpty)
  fixture.state.withLock { $0.updater = { [unowned fixture] in fixture.select("codex", npm, version: "0.180.0"); return (0, "") } }
  try await fixture.maintenance.update(harness(.codex), fixture.update(.codex))
  #expect(fixture.ran.map(\.first) == [prefix + "/bin/npm"])
}

/// One path can lead to one owner's files when the page is read and to
/// another's when the person clicks, or as the update is about to run.
@Test func anUpdateIsForTheInstallationThatWasShownAndNoOther() async throws {
  let fixture = try Fixture()
  let claude = try harness(.claudeCode), maintenance = fixture.maintenance
  for channel in ["latest", "stable"] {
    fixture.state.withLock { $0.pages["https://downloads.claude.ai/claude-code-releases/\(channel)"] = "2.1.0" }
  }
  fixture.publish("2.1.0", "@anthropic-ai/claude-code")
  let path = try fixture.claudeNative("2.0.0")
  fixture.select("claude", path, version: "2.0.0")
  func refusal(_ request: RuntimeInstall) async -> String? {
    do { try await maintenance.update(claude, request) } catch {
      #expect(fixture.ran.isEmpty)
      return "\(error)"
    }
    return nil
  }
  let shown = try fixture.update(.claudeCode)
  #expect(await refusal(RuntimeInstall(intent: .update))?.contains("not the one the update was for") == true)

  // The vendor's link now leads to npm's package, at the same path.
  let package = try #require(CLIInstallation.real(fixture.npm(fixture.home + "/.local", "@anthropic-ai/claude-code", "claude")))
  #expect(try fixture.read(.claudeCode, path).report.owner == .npm && CLIInstallation.real(path) == package)
  #expect(await refusal(shown)?.contains("not the one the update was for") == true)

  // Its channel changed since: what was newest then may not be now.
  _ = try fixture.claudeNative("2.0.0")
  try fixture.file(fixture.home + "/.claude/settings.json", #"{"autoUpdatesChannel":"stable"}"#)
  #expect(await refusal(shown)?.contains("not the one the update was for") == true)

  // Everything was right when the update began, and the link moved while sessions ended.
  let late = try fixture.update(.claudeCode) { [unowned fixture] in
    _ = try? fixture.npm(fixture.home + "/.local", "@anthropic-ai/claude-code", "claude")
    return 0
  }
  #expect(await refusal(late)?.contains("changed on this machine as its update began") == true)

  // A newer release of the same installation is still that one.
  _ = try fixture.claudeNative("2.0.0")
  let same = try fixture.update(.claudeCode)
  _ = try fixture.claudeNative("2.0.1")
  fixture.select("claude", path, version: "2.0.1")
  fixture.state.withLock { $0.updater = { [unowned fixture] in fixture.select("claude", path, version: "2.1.0"); return (0, "") } }
  #expect(await refusal(same) == nil)
  #expect(fixture.ran == [[path, "update"]])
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
  let codex = try harness(.codex), maintenance = fixture.maintenance
  func run(_ output: String = "done", status: Int32 = 0, _ change: @escaping @Sendable (inout Fixture.State) -> Void = { _ in }) async throws -> String? {
    fixture.select("codex", npm, version: "codex-cli 1.0.0")
    fixture.state.withLock { $0.ran = []; $0.updater = { [unowned fixture] in
      fixture.state.withLock { change(&$0) }
      return (status, output)
    } }
    do { try await maintenance.update(codex, fixture.update(.codex)) } catch { return "\(error)" }
    return nil
  }
  // The registry can't be reached: there is no release to verify, so nothing is run.
  let unknown = try await run()
  #expect(unknown?.contains("tell which release comes after Codex 1.0.0") == true && fixture.ran.isEmpty, "\(unknown ?? "nil")")
  // Nor is anything run without a newer one, or for a channel that is behind.
  for version in ["1.0.0", "0.9.0"] {
    fixture.publish(version)
    #expect(try await run() == nil && fixture.ran.isEmpty)
  }
  fixture.publish("1.2.0")
  #expect(try await run { $0.versions[npm] = "codex-cli 1.2.0" } == nil && fixture.ran.count == 1)
  // One published while it ran is newer still.
  #expect(try await run { $0.versions[npm] = "codex-cli 1.3.0" } == nil)
  let unchanged = try await run("already installed")
  #expect(unchanged?.contains("still on 1.0.0, and 1.2.0 is out") == true && unchanged?.contains("already installed") == true)
  #expect(try await run { $0.versions[npm] = "codex-cli 1.1.0" }?.contains("only on 1.1.0, and 1.2.0 is out") == true)
  #expect(try await run { $0.versions[npm] = "codex-cli 1.2.0-alpha.1" }?.contains("only on 1.2.0-alpha.1") == true)
  #expect(try await run { $0.versions[npm] = "codex-cli 0.9.0" }?.contains("went back from 1.0.0 to 0.9.0") == true)
  #expect(try await run { $0.versions[npm] = nil }?.contains("does not run now") == true)
  #expect(try await run { $0.found["codex"] = nil }?.contains("does not run now") == true)
  #expect(try await run("EACCES", status: 243)?.contains("Codex is on 1.0.0") == true)
  let brew = try fixture.cask("codex", "1.2.0", "codex")
  #expect(try await run { $0.found["codex"] = brew; $0.versions[brew] = "1.2.0" }?.contains("another Codex, at \(brew)") == true)
  #expect(!fixture.updates.isUpdating("codex"))
}

@Test func onlyARequestThatSaysSoUpdates() async throws {
  let fixture = try Fixture()
  let codex = try harness(.codex), maintenance = fixture.maintenance
  fixture.state.withLock { $0.pages["https://releases.openai.com/codex/channels/latest"] = #"{"tag_name":"rust-v1.1.0"}"# }
  await #expect(throws: ProtocolError.self) { try await maintenance.carryOut(codex, RuntimeInstall(intent: .update)) }
  let path = try fixture.codexStandalone("1.0.0")
  fixture.select("codex", path, version: "1.0.0")
  // An earlier release's app says neither. Its page may be old and mean to install what is here by now,
  // so a CLI that is behind is left as it is, as with an install and with a word this server doesn't know.
  for request in [RuntimeInstall(), RuntimeInstall(intent: .install), RuntimeInstall(intent: .init(rawValue: "repair"))] {
    try await maintenance.carryOut(codex, request)
    #expect(fixture.ran.isEmpty)
  }
  let old = try JSONDecoder().decode(InstallRuntime.self, from: Data(#"{"runtime":"codex"}"#.utf8))
  try await maintenance.carryOut(codex, RuntimeInstall(intent: old.intent, installation: old.installation))
  #expect(fixture.ran.isEmpty)
  fixture.state.withLock { $0.updater = { [unowned fixture] in fixture.select("codex", path, version: "1.1.0"); return (0, "") } }
  try await maintenance.carryOut(codex, fixture.update(.codex))
  #expect(fixture.ran == [[path, "update"]])

  // A missing CLI is installed either way.
  for request in [RuntimeInstall(), RuntimeInstall(intent: .install)] {
    fixture.select("codex", nil, version: nil)
    try await maintenance.carryOut(codex, request)
    #expect(fixture.ran.last == ["/bin/sh", "-c", try #require(codex.install?.command)])
  }
  // A prerelease on no known channel is not moved back to the released line.
  fixture.state.withLock { $0.ran = [] }
  fixture.select("codex", path, version: "codex-cli 1.1.0-alpha.2")
  await #expect(throws: ProtocolError.self) { try await maintenance.carryOut(codex, fixture.update(.codex)) }
  // An installation nobody can vouch for is refused with its guidance, not run.
  fixture.select("codex", try fixture.file(fixture.root + "/bin/codex"), version: "1.0.0")
  let refused = await #expect(throws: ProtocolError.self) { try await maintenance.carryOut(codex, fixture.update(.codex)) }
  #expect(refused?.message.contains("leaves it alone") == true && fixture.ran.isEmpty)
}

@Test func whatStillRunsTheCLIHoldsOffItsUpdate() async throws {
  let fixture = try Fixture()
  let maintenance = fixture.maintenance
  let npm = try fixture.npm(fixture.root + "/node", "@anthropic-ai/claude-code", "claude")
  let file = try #require(CLIInstallation.real(npm))
  fixture.publish("2.1.0", "@anthropic-ai/claude-code")
  func refusal(_ programs: [RunningProgram]?, _ kind: RuntimeKind = .claudeCode, release: Int = 0) async throws -> String? {
    let harness = try harness(kind), command = try #require(harness.cliCommand)
    let path = try #require(fixture.state.withLock { $0.found[command] })
    fixture.select(command, path, version: "2.0.0")
    fixture.state.withLock { $0.programs = programs; $0.ran = []; $0.updater = { [unowned fixture] in
      fixture.select(command, path, version: "2.1.0")
      return (0, "")
    } }
    do { try await maintenance.update(harness, fixture.update(kind, release: { release })) } catch {
      #expect(fixture.ran.isEmpty)
      return "\(error)"
    }
    return nil
  }
  fixture.select("claude", npm, version: "2.0.0")
  #expect(try await refusal([], release: 2)?.contains("2 chats") == true)
  #expect(try await refusal(nil)?.contains("could not see") == true)
  #expect(try await refusal([RunningProgram(pid: 91, path: file)])?.contains("process 91") == true)
  #expect(try await refusal([RunningProgram(pid: 92, path: fixture.root + "/other/claude")]) == nil)
  // Node that titled itself, as Claude Code does, can't be told apart from another's.
  #expect(try await refusal([RunningProgram(pid: 93, path: "/usr/bin/node", arguments: ["claude", ""])])?.contains("Process 93 (claude) may be running") == true)
  // Any Woven server's use of it, Pi Durable's or channels'.
  let use = try #require(CLIUpdates(folder: fixture.updates.folder).useNow("claude"))
  #expect(try await refusal([])?.contains("in use by Woven Matter") == true)
  use.end()
  #expect(try await refusal([]) == nil)

  // Claude Code's own installation is no different. Codex's keeps what runs, so only Woven's own use waits.
  let native = try fixture.claudeNative("2.0.0")
  fixture.select("claude", native, version: "2.0.0")
  fixture.state.withLock { $0.pages["https://downloads.claude.ai/claude-code-releases/latest"] = "2.1.0" }
  #expect(try await refusal([RunningProgram(pid: 94, path: CLIInstallation.real(native))])?.contains("process 94") == true)
  let codex = try fixture.codexStandalone("2.0.0")
  fixture.select("codex", codex, version: "2.0.0")
  fixture.state.withLock { $0.pages["https://releases.openai.com/codex/channels/latest"] = #"{"tag_name":"rust-v2.1.0"}"# }
  // What a Node program with a title of its own runs is no doubt for a CLI that is a program itself, only for a script.
  let titled = [RunningProgram(pid: 96, path: "/usr/bin/node", arguments: ["my-server"])]
  for (kind, command, path, page) in [
    (RuntimeKind.claudeCode, "claude", native, "https://downloads.claude.ai/claude-code-releases/latest"),
    (.grokBuild, "grok", try fixture.link(fixture.home + "/.grok/bin/grok", to: fixture.file(fixture.home + "/.grok/downloads/grok-2")), "https://x.ai/cli/stable"),
    (.openCode, "opencode", try fixture.file(fixture.home + "/.opencode/bin/opencode"), "https://opencode.ai/update/api/latest/cli/npm"),
  ] {
    fixture.state.withLock { $0.pages[page] = kind == .openCode ? #"{"version":"2.1.0"}"# : "2.1.0" }
    fixture.select(command, path, version: "2.0.0")
    let file = try #require(CLIInstallation.real(path))
    try Data([0xcf, 0xfa, 0xed, 0xfe]).write(to: URL(fileURLWithPath: file))
    #expect(try await refusal(titled, kind) == nil, "\(kind)")
    #expect(try await refusal(titled + [RunningProgram(pid: 97, path: file)], kind)?.contains("process 97") == true, "\(kind)")
    try fixture.file(file, "#!/usr/bin/env node\n")
    #expect(try await refusal(titled, kind)?.contains("Process 96 (my-server) may be running") == true, "\(kind)")
  }
  let running = [RunningProgram(pid: 95, path: CLIInstallation.real(codex))]
  #expect(try await refusal(running, .codex) == nil)
  let chat = try #require(fixture.updates.useNow("codex"))
  #expect(try await refusal(running, .codex)?.contains("in use by Woven Matter") == true)
  chat.end()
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
    let use = try await other.use("claude")
    started.withLock { $0 = true }
    return use
  }
  try await Task.sleep(for: .milliseconds(400))
  // It waits with nothing in hand that the update would wait for.
  #expect(!started.withLock { $0 } && fixture.updates.users("claude") == [])
  hold.end()
  let use = try await start.value
  #expect(fixture.updates.users("claude") == [getpid()] && fixture.updates.users("codex") == [])
  use.end()
  use.end()
  #expect(fixture.updates.users("claude") == [])
  do { _ = try await other.use("claude") }
  #expect(fixture.updates.users("claude") == [])
  // A start that is given up on stops waiting.
  let again = try other.begin("claude", name: "Claude Code")
  let waiting = Task { try await other.use("claude") }
  waiting.cancel()
  await #expect(throws: (any Error).self) { try await waiting.value }
  again.end()

  // What a server that died left behind holds nothing, even once its process id is another's. A mark nobody
  // can be told from holds.
  let dead = Process()
  dead.executableURL = URL(fileURLWithPath: "/usr/bin/true")
  try dead.run()
  dead.waitUntilExit()
  let folder = fixture.updates.folder
  let unknown = folder.appendingPathComponent("claude.updating.someone")
  try Data().write(to: unknown)
  #expect(other.isUpdating("claude") && other.useNow("claude") == nil)
  try FileManager.default.removeItem(at: unknown)
  for holder in [dead.processIdentifier, -dead.processIdentifier, getpid()] {
    let mark = folder.appendingPathComponent("claude.updating.\(holder).a")
    try Data().write(to: mark)
    try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -400 * 24 * 3600)], ofItemAtPath: mark.path)
    #expect(!other.isUpdating("claude") && !FileManager.default.fileExists(atPath: mark.path), "\(holder)")
  }
  let gone = folder.appendingPathComponent("claude.use.\(dead.processIdentifier).a"), reused = folder.appendingPathComponent("claude.use.\(getpid()).b")
  for file in [gone, reused] { try Data().write(to: file) }
  try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -400 * 24 * 3600)], ofItemAtPath: reused.path)
  #expect(other.users("claude") == [])
  #expect(!FileManager.default.fileExists(atPath: gone.path) && !FileManager.default.fileExists(atPath: reused.path))
}

/// Starts and updates of several servers at once: a CLI is never used while
/// it is replaced, whichever comes first, and none waits for ever.
@Test(.timeLimit(.minutes(1)))
func startsAndUpdatesOfSeveralServersNeverOverlap() async throws {
  let fixture = try Fixture()
  let npm = try fixture.npm(fixture.root + "/node", "@anthropic-ai/claude-code", "claude")
  fixture.publish("2.1.0", "@anthropic-ai/claude-code")
  fixture.select("claude", npm, version: "2.0.0")
  struct Seen { var using = 0, replacing = 0, overlaps = 0, used = 0, replaced = 0, refused = 0 }
  let seen = Mutex(Seen())
  var base = fixture.maintenance
  base.patience = .milliseconds(30)
  base.change = { _, _, _, _, _ in
    seen.withLock { $0.replacing += 1; if $0.using > 0 || $0.replacing > 1 { $0.overlaps += 1 } }
    try? await Task.sleep(for: .milliseconds(15))
    seen.withLock { $0.replacing -= 1; $0.replaced += 1; if $0.using > 0 { $0.overlaps += 1 } }
    return (0, "")
  }
  let maintenance = base, claude = try harness(.claudeCode), request = try fixture.update(.claudeCode)
  try await withThrowingTaskGroup(of: Void.self) { group in
    for server in 0..<8 {
      let updates = CLIUpdates(folder: fixture.updates.folder)
      group.addTask {
        for _ in 0..<12 {
          let use = try await updates.use("claude")
          seen.withLock { $0.using += 1; $0.used += 1; if $0.replacing > 0 { $0.overlaps += 1 } }
          try await Task.sleep(for: .milliseconds(Int.random(in: 0...8)))
          seen.withLock { $0.using -= 1 }
          use.end()
          try await Task.sleep(for: .milliseconds(Int.random(in: 20...60)))
        }
      }
      guard server < 3 else { continue }
      group.addTask {
        for _ in 0..<12 {
          do { try await maintenance.update(claude, request) } catch let error as ProtocolError where error.code == .busy {
            seen.withLock { $0.refused += 1 }
          } catch is RuntimeError {
            // The stand-in's version never changes, which the update says.
          }
          try await Task.sleep(for: .milliseconds(Int.random(in: 5...40)))
        }
      }
    }
    try await group.waitForAll()
  }
  let result = seen.withLock { $0 }
  #expect(result.overlaps == 0 && result.used == 96 && result.replaced > 0, "\(result)")
  #expect(fixture.updates.users("claude") == [] && !fixture.updates.isUpdating("claude"))
}

/// A process uses its CLI from before it starts until it has ended.
@Test(.timeLimit(.minutes(1)))
func aProcessUsesItsCLIUntilItEnds() async throws {
  let fixture = try Fixture()
  let use = try #require(fixture.updates.useNow("codex"))
  let child = try ChildProcess(executable: "/bin/sleep", arguments: ["30"], directory: "/", environment: [:], use: use)
  #expect(fixture.updates.users("codex") == [getpid()])
  await child.stop()
  for _ in 0..<100 where fixture.updates.users("codex") != [] { try await Task.sleep(for: .milliseconds(20)) }
  #expect(fixture.updates.users("codex") == [])
  // One that never started uses nothing.
  let failed = try #require(fixture.updates.useNow("codex"))
  #expect(throws: (any Error).self) {
    _ = try ChildProcess(executable: "/bin/sleep", arguments: [], directory: fixture.root + "/missing", environment: [:], use: failed)
  }
  #expect(fixture.updates.users("codex") == [])
}

/// Pi Durable's and channels' side of it, in their own process.
@Test(.enabled(if: Resources.node != nil), .timeLimit(.minutes(1)))
func nodesUsesAndThisServersUpdatesSeeEachOther() async throws {
  let fixture = try Fixture()
  let module = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
    .appendingPathComponent("../../../default-agent/src/claude-use.mjs").standardizedFileURL
  let script = fixture.root + "/use.mjs"
  try fixture.file(script, """
    import { useClaude } from \(String(decoding: try JSONEncoder().encode(module.absoluteString), as: UTF8.self));
    process.stdin.setEncoding('utf8');
    let end;
    process.stdin.on('data', async text => {
      for (const word of text.trim().split('\\n')) {
        if (word === 'use') { end = await useClaude({ folder: process.argv[2] }); console.log('using'); }
        if (word === 'end') { end(); console.log('ended'); }
      }
    });
    """)
  let node = try ChildProcess(executable: try #require(Resources.node), arguments: [script, fixture.updates.folder.path], directory: "/", environment: [:])
  var lines = node.lines.makeAsyncIterator()
  node.send("use")
  #expect(await lines.next() == "using")
  #expect(fixture.updates.users("claude") == [node.pid])
  node.send("end")
  #expect(await lines.next() == "ended" && fixture.updates.users("claude") == [])
  let hold = try fixture.updates.begin("claude", name: "Claude Code")
  node.send("use")
  try await Task.sleep(for: .milliseconds(600))
  #expect(fixture.updates.users("claude") == [])
  hold.end()
  #expect(await lines.next() == "using" && fixture.updates.users("claude") == [node.pid])
  // One that dies with a use in hand holds nothing.
  await node.stop()
  for _ in 0..<100 where fixture.updates.users("claude") != [] { try await Task.sleep(for: .milliseconds(20)) }
  #expect(fixture.updates.users("claude") == [])
}

/// Real programs: an npm package's command runs under an interpreter that is
/// installed elsewhere, so its process is not a file of the package's.
@Test(.timeLimit(.minutes(1)))
func aScriptsInterpreterCountsAsRunningItsPackage() async throws {
  let fixture = try Fixture()
  let prefix = fixture.root + "/tools", command = try fixture.npm(prefix, "@anthropic-ai/claude-code", "claude")
  let root = prefix + "/lib/node_modules/@anthropic-ai/claude-code", file = try #require(CLIInstallation.real(command))
  func seen(_ program: ChildProcess) async throws -> Bool? {
    // The shell that starts it is replaced by it in a moment.
    try await Task.sleep(for: .milliseconds(500))
    let found = try #require(RunningProgram.all()?.first { $0.pid == program.pid })
    #expect(!CLIInstallation.inside(found.path ?? "", root))
    return found.runs(from: root)
  }
  try fixture.file(file, "#!/bin/sh\nsleep 30 & wait\n")
  let shell = try ChildProcess(executable: command, arguments: [], directory: "/", environment: [:])
  #expect(try await seen(shell) == true)
  await shell.stop()

  guard let node = Resources.node else { return }
  try fixture.file(file, "#!/usr/bin/env node\nif (process.argv[2]) process.title = process.argv[2];\nsetTimeout(() => {}, 30000);\n")
  let other = try fixture.file(fixture.root + "/other/app.js", "setTimeout(() => {}, 30000);\n")
  let path = ["PATH": (node as NSString).deletingLastPathComponent + ":/usr/bin:/bin"]
  let started: [(ChildProcess, Bool?)] = [
    (try ChildProcess(executable: command, arguments: [], directory: "/", environment: path), true),
    // By a path of its own from where it works.
    (try ChildProcess(executable: node, arguments: ["--no-warnings", "bin/claude"], directory: prefix, environment: path), true),
    // It gives itself a title, as Claude Code does: in doubt.
    (try ChildProcess(executable: command, arguments: ["claude"], directory: "/", environment: path), nil),
    (try ChildProcess(executable: node, arguments: [other], directory: "/", environment: path), false),
  ]
  for (program, expected) in started { #expect(try await seen(program) == expected, "\(program.pid)") }

  // And an update of it is refused while the terminal's runs, with the real list of programs.
  fixture.publish("2.1.0", "@anthropic-ai/claude-code")
  fixture.select("claude", command, version: "2.0.0")
  var maintenance = fixture.maintenance
  maintenance.programs = { RunningProgram.all()?.filter { program in started.contains { $0.0.pid == program.pid } } }
  let refused = await #expect(throws: ProtocolError.self) { try await maintenance.update(harness(.claudeCode), fixture.update(.claudeCode)) }
  #expect(refused?.code == .busy && fixture.ran.isEmpty)
  for (program, _) in started { await program.stop() }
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
  let running = try #require(RunningProgram.all()).filter { $0.runs(from: fixture.root + "/tool") == true }
  #expect(running.map(\.pid) == [child.processIdentifier])
  let started = try #require(RunningProgram.started(child.processIdentifier))
  #expect(abs(started.timeIntervalSinceNow) < 30)
}

/// Only what the provider's own CLI says of itself on its standard output is its version.
@Test func aVersionIsOnlyWhatTheProviderSaysOfItself() async throws {
  func read(_ kind: RuntimeKind, _ text: String) throws -> String? { versionNumber(text, of: try harness(kind)) }
  for (kind, said) in [(RuntimeKind.claudeCode, "2.1.358 (Claude Code)"), (.codex, "codex-cli 2.1.358"),
                       (.grokBuild, "grok 2.1.358 (6601fc1d2a9d) [stable]"), (.openCode, "opencode v2.1.358"), (.openCode, "2.1.358")] {
    #expect(try read(kind, said + "\n") == "2.1.358", "\(said)")
    for other in ["(node:12) Warning: needs Node 20.1.0 or newer", "Node.js v18.0.0 is deprecated", "Update 9.9.9 is out!"] {
      // A warning beside it changes nothing when the line names the CLI. A bare number has to be all there is.
      #expect(try read(kind, other + "\n" + said) == (said == "2.1.358" ? nil : "2.1.358"), "\(other) \(said)")
      #expect(try read(kind, other) == nil, "\(other)")
    }
    for broken in ["development", "", "unknown", said + "\n" + said.replacingOccurrences(of: "2.1.358", with: "2.1.359"),
                   said.replacingOccurrences(of: "2.1.358", with: "2"), said.replacingOccurrences(of: "2.1.358", with: "2.1.358beta"),
                   said.replacingOccurrences(of: "2.1.358", with: "2.1.")] {
      #expect(try read(kind, broken) == nil, "\(broken)")
    }
  }
  #expect(try read(.codex, "codex-cli 0.171.0-alpha.3") == "0.171.0-alpha.3" && read(.codex, "codex-cli 1.2.0+build.5") == "1.2.0")
  // Another program of the name says another one.
  #expect(try read(.codex, "node v20.1.0") == nil && read(.grokBuild, "codex-cli 1.0.0") == nil)

  // A real program: what it writes to its standard error is never read, before an update or after.
  let fixture = try Fixture()
  let path = try fixture.codexStandalone("1.0.0")
  fixture.select("codex", path, version: nil)
  fixture.state.withLock { $0.pages["https://releases.openai.com/codex/channels/latest"] = #"{"tag_name":"rust-v1.1.0"}"# }
  var maintenance = fixture.maintenance
  maintenance.run = CLIMaintenance().run
  let file = try #require(CLIInstallation.real(path))
  func update(_ before: String, _ after: String = "exit 1") async throws -> String? {
    try fixture.file(file, "#!/bin/sh\n\(before)\n")
    fixture.state.withLock { $0.ran = []; $0.updater = { [unowned fixture] in
      _ = try? fixture.file(file, "#!/bin/sh\n\(after)\n")
      return (0, "")
    } }
    do { try await maintenance.update(harness(.codex), fixture.update(.codex)) } catch { return "\(error)" }
    return nil
  }
  let warns = "echo '(node:1) Warning: 9.9.9' >&2; "
  for unknown in ["echo development", "echo 'codex-cli 1.0.0' >&2", "echo 'needs 1.0.0 of node'"] {
    #expect(try await update(unknown)?.contains("gives no version") == true && fixture.ran.isEmpty, "\(unknown)")
  }
  #expect(try await update(warns + "echo codex-cli 1.0.0", warns + "echo codex-cli 1.1.0") == nil && fixture.ran.count == 1)
  for unknown in ["echo development", "echo 'codex-cli 1.1.0' >&2", warns + "echo"] {
    #expect(try await update("echo codex-cli 1.0.0", unknown)?.contains("gives no version") == true && fixture.ran.count == 1, "\(unknown)")
  }
}

/// Settings that are there and can't be followed are no default: the updater
/// might take another channel or another installation than Woven Matter believes.
@Test func settingsThatCanNotBeReadHoldOffTheUpdate() async throws {
  let fixture = try Fixture()
  let claude = try fixture.claudeNative("2.0.0"), settings = fixture.home + "/.claude/settings.json"
  let npm = try fixture.npm(fixture.root + "/node", "@anthropic-ai/claude-code", "claude")
  func channels() throws -> [String?] {
    try [claude, npm].map { path in
      let found = try fixture.read(.claudeCode, path)
      #expect((found.updater == nil) == (found.channel == nil) && (found.updater != nil || found.guidance?.contains("channel") == true))
      return found.channel
    }
  }
  #expect(try channels() == ["latest", "latest"])
  for (text, channel) in [("{}", "latest"), (#"{"autoUpdatesChannel":"stable"}"#, "stable"), ("", nil), ("{", nil), ("[]", nil),
                          (#"{"autoUpdatesChannel":null}"#, nil), (#"{"autoUpdatesChannel":["stable"]}"#, nil),
                          ("{\"autoUpdatesChannel\":\"stable\" oops}", nil)] as [(String, String?)] {
    try fixture.file(settings, text)
    #expect(try channels() == [channel, channel], "\(text)")
  }
  try FileManager.default.removeItem(atPath: settings)
  try fixture.link(settings, to: fixture.root + "/missing.json")
  #expect(try channels() == [nil, nil])
  try fixture.file(settings, "{}")
  if getuid() != 0 {
    try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: settings)
    #expect(try channels() == [nil, nil])
  }

  let grok = try fixture.link(fixture.home + "/.grok/bin/grok", to: fixture.file(fixture.home + "/.grok/downloads/grok-1"))
  let config = fixture.home + "/.grok/config.toml"
  func vendor(_ text: String) throws -> String? {
    try fixture.file(config, text)
    let found = try fixture.read(.grokBuild, grok)
    #expect((found.updater == nil) == (found.guidance != nil), "\(text)")
    return found.updater == nil ? nil : found.channel
  }
  #expect(try fixture.read(.grokBuild, grok).channel == "stable")
  // Every way to write the two keys, and text that only looks like them.
  for text in ["[cli]\ninstaller = \"internal\"\nchannel = 'alpha' # mine\n", "cli.installer = \"internal\"\ncli.channel = \"alpha\"",
               "[ \"cli\" ]\n\"channel\"=\"alpha\"\r\n", "'cli' . \"channel\" = \"alpha\"", "[other]\na = [1,\n  \"]\", # ]\n]\n[cli]\nchannel = \"alpha\"",
               "note = \"\"\"\n[cli]\ninstaller = \"npm\"\n\"\"\"\n[cli]\nchannel = \"alpha\""] {
    #expect(try vendor(text) == "alpha", "\(text)")
  }
  for text in ["", "# [cli]\n", "[cli]\nauto_update = true", "[cli.more]\ninstaller = \"npm\"", "[other]\ninstaller = \"npm\"\nchannel = \"alpha\"", "x = { cli = 1 }\nwhen = 2026-01-02T03:04:05Z"] {
    #expect(try vendor(text) == "stable", "\(text)")
  }
  for text in ["cli.installer = \"npm\"", "\"cli\".'installer' = \"npm\"", "[\"cli\"]\n'installer' = \"npm\"", "cli = { installer = \"npm\" }",
               "[cli]\ninstaller = \"\"\"npm\"\"\"", "[cli]\ninstaller = \"n\\u0070m\"", "[cli]\ninstaller = 3", "[[cli]]\ninstaller = \"npm\"",
               "[cli]\ninstaller = \"internal\"\ninstaller = \"npm\"", "[cli.installer]\nname = \"npm\"", "[cli]\nchannel = true",
               "\"c\\u006ci\".installer = \"npm\"", "[cli\nchannel = \"alpha\"", "[cli]\nchannel = \"alpha", "[cli]\nchannel \"alpha\"", "[cli]\na = [1,\nchannel = \"alpha\"",
               "a = \"\\"] {
    #expect(try vendor(text) == nil, "\(text)")
  }
}

/// A Mac and a Linux machine on different releases, either way round.
@Test func aServerIsAskedOnlyForWhatItSaidItCanDo() async throws {
  // What the release before this one answers, and a newer server, read by this release's app.
  let old = #"{"runtime":"codex","name":"Codex","installed":true,"installingAdapter":false,"version":"1.0.0","latestVersion":"1.1.0","accounts":[]}"#
  var status = try JSONDecoder().decode(RuntimeStatus.self, from: Data(old.utf8))
  #expect(status.updateAvailable && status.request(.update) == nil && status.request(.install) == nil)
  // One that names an installation but not that it follows the intent is no better, nor is the reverse.
  status.installation = RuntimeInstallation(owner: .npm, path: "/bin/codex", canUpdate: true)
  #expect(status.request(.update) == nil && status.request(.install) == nil)
  status.followsIntent = true
  #expect(status.request(.update)?.installation == status.installation?.identity && status.request(.update)?.intent == .update)
  #expect(status.request(.install)?.intent == .install)
  status.installation?.canUpdate = false
  #expect(status.request(.update) == nil)
  status.installation = nil
  #expect(status.request(.update) == nil)
  // The release before this one's app reads this server's answer, and its request never updates (`onlyARequestThatSaysSoUpdates`).
  struct Before: Decodable { var runtime: String; var installed: Bool; var version: String? }
  #expect(try JSONDecoder().decode(Before.self, from: JSONEncoder().encode(status)).version == "1.0.0")
}

@Test func aCLIWithoutWhatWovenNeedsSaysSo() async throws {
  let fixture = try Fixture()
  let codex = try harness(.codex), openCode = try harness(.openCode)
  #expect(openCode.needs?.arguments == ["serve", "--help"] && openCode.needs?.shows == "--stdio")
  let path = try fixture.codexStandalone("0.1.0"), server = try fixture.file(fixture.home + "/.opencode/bin/opencode")
  func lacks(_ status: Int32, _ output: String, _ harness: Harness? = nil) async throws -> String? {
    var reported = RuntimeStatus(runtime: .codex, name: "", installed: true, version: "0.1.0")
    fixture.state.withLock { $0.help = (status, output) }
    await fixture.maintenance.describe(&reported, harness ?? codex, at: harness == nil ? path : server)
    return reported.incompatible
  }
  // A failure, an answer that is no help, and one that says nothing prove nothing, and are not remembered.
  #expect(try await lacks(1, "dyld: Library not loaded. Usage of this library is an invalid argument") == nil)
  #expect(try await lacks(-1, "Usage: codex [OPTIONS]") == nil)
  #expect(try await lacks(0, "warning: could not write the log") == nil)
  #expect(try await lacks(0, "") == nil)
  #expect(try await lacks(2, "error: unrecognized subcommand 'login'") == nil)
  #expect(try await lacks(0, "Codex CLI\nUsage: codex [OPTIONS] [PROMPT]")?.contains("app server") == true)
  // That is remembered until the CLI changes, and then asked again.
  #expect(try await lacks(0, "Usage: codex app-server [OPTIONS]") != nil)
  _ = try fixture.codexStandalone("0.2.0")
  #expect(try await lacks(2, "error: unrecognized subcommand 'app-server'")?.contains("app server") == true)
  _ = try fixture.codexStandalone("0.3.0")
  #expect(try await lacks(0, "Usage: codex app-server [OPTIONS]") == nil)
  #expect(try await lacks(1, "anything") == nil)

  // OpenCode is asked for the server Woven Matter runs, not for its list of sign-ins.
  #expect(try await lacks(0, "USAGE\n  opencode serve [flags]\n  --port integer", openCode)?.contains("--stdio") == true)
  _ = try fixture.file(server, "#!/bin/sh\n# newer\n")
  #expect(try await lacks(0, "USAGE\n  opencode serve [flags]\n  --stdio", openCode) == nil)
}
