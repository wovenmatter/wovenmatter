import Foundation
import Testing
import WovenLibrary
import WovenProtocol
@testable import WovenServerKit

/// SSH reaches an installed Linux machine with exactly the host and user given
/// at install, overriding none of the person's SSH settings, and every command
/// there first checks that the server there is that machine: a host that now
/// names another machine, or one without the server, is refused unchanged.
@Test
func sshUsesTheInstalledRouteAndRefusesAnotherMachine() async throws {
  let install = LinuxInstall(bundle: URL(fileURLWithPath: "/"), instance: "check", port: 0, appVersion: "0", standIn: false)
  let target = LinuxInstall.Target(host: "linux-machine.example.ts.net", user: "person", machineID: "machine-a")
  let arguments = try install.sshArguments(target, script: "echo changed")
  #expect(Array(arguments.suffix(2).prefix(1)) == ["linux-machine.example.ts.net"])
  #expect(arguments.contains("person"))
  #expect(!arguments.contains { $0.hasPrefix("HostName") })

  // Runs the remote command here, with HOME standing in for the other machine.
  let home = FileManager.default.temporaryDirectory.appendingPathComponent("woven-ssh-\(UUID().uuidString)")
  defer { try? FileManager.default.removeItem(at: home) }
  let data = home.appendingPathComponent(".local/share/woven-server-check/data")
  try FileManager.default.createDirectory(at: data, withIntermediateDirectories: true)
  func run(_ machineID: String?) async throws -> (status: Int32, output: String, errors: String) {
    if let machineID { try Data((machineID + "\n").utf8).write(to: data.appendingPathComponent("machine-id")) }
    let command = try #require(arguments.last)
    return await ChildProcess.run("/bin/sh", ["-c", command], environment: ["HOME": home.path], mergeErrors: false)
  }
  #expect(try await run("machine-a").output == "changed\n")
  #expect(try await run("machine-b").status == 97)
  try FileManager.default.removeItem(at: data.appendingPathComponent("machine-id"))
  #expect(try await run(nil).status == 97)

  // The install script's stage lines come before the machine id it ends with.
  let output = "\(LinuxInstall.marker)node\n\(LinuxInstall.marker)starting\nmachine-a\n"
  #expect(output.split(separator: "\n").compactMap { LinuxInstall.stage(marked: String($0)) } == [.node, .starting])
  #expect(LinuxInstall.machineID(output) == "machine-a")
}

/// A server a Mac installed keeps how that Mac reached it on its own row from
/// its first start, so the row never reaches another machine without it.
@Test(.timeLimit(.minutes(1)))
func anInstalledServerKeepsItsSSHRouteOnItsOwnRow() async throws {
  let folder = FileManager.default.temporaryDirectory.appendingPathComponent("woven-server-\(UUID().uuidString)")
  var options = WovenServer.Options(
    dataFolder: folder, socketPath: nil, listen: nil, appVersion: "test", machineName: "Box",
    tailnet: StandInTailnet(), runtimes: [StandInRuntime()], discoveryInterval: .seconds(3600))
  options.secretStore = FileSecretStore(file: folder.appendingPathComponent("secrets.json"))
  options.sshRoute = ("box.example.ts.net", "person")
  let server = try await WovenServer.start(options)
  defer { server.stopLater() }
  let route = try #require(try await server.library.sshRoute(of: server.machineID))
  #expect(route.host == "box.example.ts.net" && route.user == "person")
}

/// A machine is reached over SSH by the host and user recorded at install,
/// or, when none was recorded, by its tailnet name, rather than refused.
@Test
func aMachineIsReachedByItsRecordedRouteOrItsTailnetName() async throws {
  let folder = FileManager.default.temporaryDirectory.appendingPathComponent("woven-route-\(UUID().uuidString)")
  defer { try? FileManager.default.removeItem(at: folder) }
  let library = try await Library.open(folder: folder, machineName: "Mac")
  let peers = PeerSync(library: library, tailnet: StandInTailnet(),
                       hello: Hello(role: .server, machine: Machine(id: library.machineID, name: "Mac"), appVersion: "0"),
                       interval: .seconds(3600))

  let unrecorded = Machine(id: "workstation-id", name: "workstation-home-1", platform: .linux)
  #expect(try await sshTarget(of: unrecorded, library: library, peers: peers)
          == LinuxInstall.Target(host: "workstation-home-1", user: nil, machineID: "workstation-id"))
  let renamed = Machine(id: "workstation-id", name: "Home workstation", platform: .linux)
  #expect(try await sshTarget(of: renamed, library: library, peers: peers) == nil)
  let named = Machine(id: "workstation-id", name: "Home workstation", ownName: "workstation-home-1", platform: .linux)
  #expect(try await sshTarget(of: named, library: library, peers: peers)?.host == "workstation-home-1")

  try await library.setSSHRoute(of: library.machineID, host: "box.example.ts.net", user: "person")
  let recorded = Machine(id: library.machineID, name: "Home workstation", platform: .linux)
  #expect(try await sshTarget(of: recorded, library: library, peers: peers)
          == LinuxInstall.Target(host: "box.example.ts.net", user: "person", machineID: library.machineID))
}

#if os(macOS)
/// What an install sends (only a Mac installs Linux machines): the server for that architecture and this Mac's
/// resources without its Node, Chromium, tests or any build of Claude Code or Codex, while
/// the packages' own lib and .bin folders stay.
@Test
func installSendsTheServerWithThisMacsResources() async throws {
  let folder = FileManager.default.temporaryDirectory.appendingPathComponent("woven-payload-\(UUID().uuidString)")
  defer { try? FileManager.default.removeItem(at: folder) }
  let bundle = folder.appendingPathComponent("linux-server"), resources = folder.appendingPathComponent("Resources")
  let files = ["woven-server", "default-agent/bin/node", "default-agent/bin/browser/chrome-headless-shell", "default-agent/test/a.mjs",
               "default-agent/lib/npm/bin/npm-cli.js",
               "default-agent/src/main.mjs", "default-agent/node_modules/a/lib/index.js", "default-agent/node_modules/.bin/a",
               "default-agent/node_modules/@anthropic-ai/claude-agent-sdk/sdk.mjs",
               "default-agent/node_modules/@anthropic-ai/claude-agent-sdk-darwin-arm64/claude",
               "channels/src/cli.ts", "channels/test/a.ts", "harnesses/catalog.json", "adapters/test/a.mjs",
               "adapters/node_modules/@openai/codex/bin/codex.js", "adapters/node_modules/@openai/codex-linux-x64/codex"]
  for file in files {
    let url = (file == "woven-server" ? folder : resources).appendingPathComponent(file)
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data(file.utf8).write(to: url)
  }
  let server = bundle.appendingPathComponent("linux-x86_64")
  try FileManager.default.createDirectory(at: server, withIntermediateDirectories: true)
  try FileManager.default.moveItem(at: folder.appendingPathComponent("woven-server"),
                                   to: server.appendingPathComponent("woven-server"))

  let install = LinuxInstall(bundle: bundle, instance: nil, port: 0, appVersion: "0", standIn: false, resources: resources)
  let staging = folder.appendingPathComponent("staging")
  try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
  let upload = try await install.payload(arch: "x86_64", in: staging)
  let listed = await ChildProcess.run("/usr/bin/tar", ["-tzf", upload.path], mergeErrors: false)
  let sent = Set(listed.output.split(separator: "\n").map(String.init).filter { !$0.hasSuffix("/") })
  #expect(sent == ["woven-server", "default-agent/src/main.mjs", "default-agent/node_modules/a/lib/index.js",
                   "default-agent/node_modules/.bin/a", "default-agent/node_modules/@anthropic-ai/claude-agent-sdk/sdk.mjs",
                   "channels/src/cli.ts", "harnesses/catalog.json", "adapters/node_modules/@openai/codex/bin/codex.js"])
}
#endif

/// The install's Chromium step downloads the recorded archive only when that
/// version is missing there, stops with its own message on a failed download
/// or a wrong SHA-256, and links the release's browser to the version's folder.
@Test
func theInstallDownloadsChromiumOnlyWhenItsVersionIsMissing() async throws {
  let folder = FileManager.default.temporaryDirectory.appendingPathComponent("woven-chromium-\(UUID().uuidString)")
  defer { try? FileManager.default.removeItem(at: folder) }
  let root = folder.appendingPathComponent("root"), stubs = folder.appendingPathComponent("stubs")
  let node = root.appendingPathComponent("node/v1"), log = folder.appendingPathComponent("downloads.log")
  let release = root.appendingPathComponent("release.next")
  // Stand-ins for curl, sha256sum and Node, which unpacks an executable shell.
  let tools = [
    stubs.appendingPathComponent("curl"): """
      #!/bin/sh
      echo "$@" >> "$STUB_LOG"
      [ -z "$STUB_CURL_FAILS" ] || exit 22
      out=; while [ $# -gt 0 ]; do [ "$1" = -o ] && out="$2"; shift; done
      printf zip > "$out"
      """,
    stubs.appendingPathComponent("sha256sum"): """
      #!/bin/sh
      echo "$STUB_SHA  $1"
      """,
    node.appendingPathComponent("bin/node"): """
      #!/bin/sh
      [ -f "$4" ] && mkdir -p "$5/chrome-headless-shell-linux64" && printf shell > "$5/chrome-headless-shell-linux64/chrome-headless-shell" \\
        && chmod 0755 "$5/chrome-headless-shell-linux64/chrome-headless-shell"
      """,
  ]
  for (url, text) in tools {
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data((text + "\n").utf8).write(to: url)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
  }
  let pinned = String(repeating: "a", count: 64)
  let step = LinuxInstall.chromiumStep(version: "1.2.3", platform: "linux64", sha256: pinned)
  func run(sha: String = pinned, curlFails: Bool = false) async throws -> (status: Int32, errors: String) {
    // Each install unpacks a fresh release.
    try? FileManager.default.removeItem(at: release)
    try FileManager.default.createDirectory(at: release.appendingPathComponent("resources/default-agent"), withIntermediateDirectories: true)
    let script = "set -eu\nroot=\"\(root.path)\"\nnode=\"\(node.path)\"\n" + step
    let result = await ChildProcess.run("/bin/sh", ["-c", script], environment: [
      "PATH": stubs.path + ":/usr/bin:/bin", "STUB_LOG": log.path, "STUB_SHA": sha, "STUB_CURL_FAILS": curlFails ? "1" : "",
    ], mergeErrors: false)
    return (result.status, result.errors)
  }
  let shell = root.appendingPathComponent("browser/1.2.3/chrome-headless-shell")
  let linked = release.appendingPathComponent("resources/default-agent/bin/browser/chrome-headless-shell")
  func downloads() -> [String] {
    ((try? String(contentsOf: log, encoding: .utf8)) ?? "").split(separator: "\n").map(String.init)
  }

  let failed = try await run(curlFails: true)
  #expect(failed.status != 0 && failed.errors.contains("Chromium could not be downloaded from cdn.playwright.dev."))
  #expect(!FileManager.default.fileExists(atPath: shell.path))

  let wrong = try await run(sha: String(repeating: "b", count: 64))
  #expect(wrong.status != 0 && wrong.errors.contains("The Chromium download from cdn.playwright.dev does not match its SHA-256."))
  #expect(!FileManager.default.fileExists(atPath: shell.path))
  #expect(!FileManager.default.fileExists(atPath: linked.path))

  try FileManager.default.removeItem(at: log)
  let installed = try await run()
  #expect(installed.status == 0, "\(installed.errors)")
  #expect(downloads().count == 1)
  #expect(downloads().first?.hasSuffix(" https://cdn.playwright.dev/builds/cft/1.2.3/linux64/chrome-headless-shell-linux64.zip") == true)
  // A stalled transfer fails on its own, well within the SSH command's time limit.
  #expect(downloads().first?.contains("--connect-timeout 20 --speed-limit 10000 --speed-time 60") == true)
  #expect(FileManager.default.isExecutableFile(atPath: shell.path))
  #expect(FileManager.default.isExecutableFile(atPath: linked.path))
  #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent("browser.next").path))

  let again = try await run()
  #expect(again.status == 0, "\(again.errors)")
  #expect(downloads().count == 1)
  #expect(FileManager.default.isExecutableFile(atPath: linked.path))
}

/// A stand-in Linux machine. `install` runs the install's own Node and command
/// steps for Node `version`, with stand-ins for curl and sha256sum.
private struct NodeMachine {
  let folder = FileManager.default.temporaryDirectory.appendingPathComponent("woven-node-\(UUID().uuidString)").resolvingSymlinksInPath()
  var home: URL { folder.appendingPathComponent("home") }
  var root: URL { home.appendingPathComponent(".local/share/woven-server") }
  /// Where earlier releases unpacked Node with its npm.
  var earlier: URL { root.appendingPathComponent("node") }
  func earlier(_ version: String) -> URL { earlier.appendingPathComponent("v\(version)") }
  var downloads: Int {
    ((try? String(contentsOf: folder.appendingPathComponent("downloads.log"), encoding: .utf8)) ?? "").split(separator: "\n").count
  }

  func write(_ text: String, to url: URL) throws {
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data((text + "\n").utf8).write(to: url)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
  }
  func link(_ url: URL, to target: String) throws {
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try FileManager.default.createSymbolicLink(atPath: url.path, withDestinationPath: target)
  }

  /// Node with its npm, as nodejs.org packs it and earlier releases unpacked it.
  func unpack(at node: URL) throws {
    try write("#!/bin/sh\necho \(node.lastPathComponent)", to: node.appendingPathComponent("bin/node"))
    try write("license", to: node.appendingPathComponent("LICENSE"))
    for tool in ["npm", "npx"] {
      try write("#!/bin/sh\necho earlier \(tool)", to: node.appendingPathComponent("lib/node_modules/npm/bin/\(tool)-cli.js"))
      try link(node.appendingPathComponent("bin/\(tool)"), to: "../lib/node_modules/npm/bin/\(tool)-cli.js")
    }
    try write("tar", to: node.appendingPathComponent("lib/node_modules/npm/node_modules/tar/package.json"))
  }
  /// A command installed with that npm.
  func command(_ name: String, in node: URL, _ script: String = "#!/bin/sh\necho own", package: String? = nil) throws {
    let package = package ?? "@vendor/\(name)"
    try write(script, to: node.appendingPathComponent("lib/node_modules/\(package)/cli"))
    try link(node.appendingPathComponent("bin/\(name)"), to: "../lib/node_modules/\(package)/cli")
  }

  func install(_ version: String) async throws {
    let name = "node-v\(version)-linux-x64", archive = folder.appendingPathComponent("node.tar.gz"), stubs = folder.appendingPathComponent("stubs")
    try? FileManager.default.removeItem(at: folder.appendingPathComponent("packed"))
    let packed = folder.appendingPathComponent("packed/\(name)")
    try unpack(at: packed)
    let made = await ChildProcess.run("/usr/bin/env", ["tar", "-czf", archive.path, "-C", packed.deletingLastPathComponent().path, name])
    try #require(made.status == 0)
    try write("""
      #!/bin/sh
      echo "$@" >> '\(folder.path)/downloads.log'
      while [ $# -gt 0 ]; do [ "$1" = -o ] && cp '\(archive.path)' "$2"; shift; done
      """, to: stubs.appendingPathComponent("curl"))
    try write("#!/bin/sh\necho \"sum-\(version)  $1\"", to: stubs.appendingPathComponent("sha256sum"))
    // As the install does: a new release beside the old one, which it then replaces.
    let script = """
      set -eu
      root="\(root.path)"
      rm -rf "$root/release.next"
      mkdir -p "$root/release.next"
      \(LinuxInstall.nodeStep(version: version, name: name, sha256: "sum-\(version)", browser: "1"))
      \(LinuxInstall.commandsStep)
      rm -rf "$root/release"
      mv "$root/release.next" "$root/release"
      echo finished
      """
    let result = await ChildProcess.run("/bin/sh", ["-c", script], environment: ["PATH": stubs.path + ":/usr/bin:/bin"])
    try #require(result.status == 0 && result.output.hasSuffix("finished\n"), "\(result.output)")
  }

  /// The account's own folder on the search path, and the only one: what this
  /// computer has installed never answers for the machine.
  var account: URL { folder.appendingPathComponent("account") }
  /// What `command` prints when the service runs it by name; nil when it is not found.
  func run(_ command: String) async -> String? {
    let path = LinuxInstall.servicePath(login: account.path, unit: "woven-server").replacingOccurrences(of: "%h", with: home.path)
    let result = await ChildProcess.run("/bin/sh", ["-c", "command -v \(command) >/dev/null || exit 9; \(command)"], environment: ["PATH": path])
    return result.status == 9 ? nil : result.output.trimmingCharacters(in: .whitespacesAndNewlines)
  }

  /// Everything below `url`, a link by where it points and a file by its text.
  func contents(_ url: URL) throws -> [String: String] {
    var found: [String: String] = [:]
    for path in FileManager.default.enumerator(atPath: url.path)?.compactMap({ $0 as? String }) ?? [] {
      let item = url.appendingPathComponent(path)
      switch try FileManager.default.attributesOfItem(atPath: item.path)[.type] as? FileAttributeType {
      case .typeDirectory?: found[path] = "folder"
      case .typeSymbolicLink?: found[path] = "-> " + (try FileManager.default.destinationOfSymbolicLink(atPath: item.path))
      default: found[path] = try String(contentsOf: item, encoding: .utf8)
      }
    }
    return found
  }
  var commands: Set<String> {
    Set((try? FileManager.default.contentsOfDirectory(atPath: root.appendingPathComponent("release/commands").path)) ?? [])
  }
}

/// The release carries Node alone, without its npm, and takes it from the
/// release before unless the archive changed.
@Test
func theReleaseCarriesNodeWithoutItsNPM() async throws {
  let machine = NodeMachine()
  defer { try? FileManager.default.removeItem(at: machine.folder) }
  let expected: Set<String> = ["release", "release/commands", "release/commands/node", "release/node", "release/node/LICENSE",
                               "release/node/archive-sha256", "release/node/bin", "release/node/bin/node"]
  for (version, downloads) in [("2", 1), ("2", 1), ("3", 2)] {
    try await machine.install(version)
    #expect(Set(try machine.contents(machine.root).keys) == expected)
    #expect(await machine.run("node") == "node-v\(version)-linux-x64")
    #expect(machine.downloads == downloads)
  }
}

/// Node folders of earlier releases stay exactly as they are and off the
/// search path, even one of the same version with an npm someone changed. The
/// commands someone installed there keep working by name, on the release's Node.
@Test
func commandsInstalledWithAnEarlierReleaseAreStillFound() async throws {
  let machine = NodeMachine()
  defer { try? FileManager.default.removeItem(at: machine.folder) }
  for version in ["1.9", "1.10", "2"] { try machine.unpack(at: machine.earlier(version)) }
  try machine.command("older", in: machine.earlier("1.9"), "#!/usr/bin/env node")
  try machine.command("both", in: machine.earlier("1.9"), "#!/bin/sh\necho 1.9")
  try machine.command("both", in: machine.earlier("1.10"), "#!/bin/sh\necho 1.10")
  try machine.command("current", in: machine.earlier("2"))
  try machine.write("#!/bin/sh\necho script", to: machine.earlier("2").appendingPathComponent("bin/script"))
  // What must not come back, under its own name or another.
  let changed = machine.earlier("2").appendingPathComponent("lib/node_modules/npm/bin/npm-cli.js")
  let time = try #require(FileManager.default.attributesOfItem(atPath: changed.path)[.modificationDate] as? Date)
  try machine.write("#!/bin/sh\necho changed", to: changed)
  // A restored time says nothing about who wrote the file.
  try FileManager.default.setAttributes([.modificationDate: time], ofItemAtPath: changed.path)
  try machine.link(machine.earlier("2").appendingPathComponent("bin/pn"), to: "npm")
  try machine.link(machine.earlier("2").appendingPathComponent("bin/old-node"), to: "node")
  try machine.command("pnpm", in: machine.earlier("2"), package: "pnpm")
  try machine.command("packages", in: machine.earlier("2"), package: "yarn")
  // Nor is a folder that only looks like one of theirs.
  for name in ["v1-backup", "notes", "v"] { try machine.write("#!/bin/sh\necho other", to: machine.earlier.appendingPathComponent("\(name)/bin/other")) }
  let before = try machine.contents(machine.earlier)

  for version in ["2", "3"] {
    try await machine.install(version)
    #expect(machine.commands == ["node", "older", "both", "current", "script"])
    #expect(await machine.run("node") == "node-v\(version)-linux-x64")
    #expect(await machine.run("older") == "node-v\(version)-linux-x64")
    #expect(await machine.run("both") == "1.10")
    #expect(await machine.run("current") == "own")
    #expect(await machine.run("script") == "script")
    for gone in ["npm", "npx", "pn", "old-node", "pnpm", "packages", "other"] { #expect(await machine.run(gone) == nil, "\(gone)") }
    #expect(try machine.contents(machine.earlier) == before)
  }

}

/// The account's own search path comes first, its Node and npm included, and
/// the service falls back to a plain one for an account that reports none.
@Test
func theAccountsOwnCommandsComeFirst() async throws {
  let machine = NodeMachine()
  defer { try? FileManager.default.removeItem(at: machine.folder) }
  try machine.unpack(at: machine.earlier("2"))
  try machine.command("current", in: machine.earlier("2"))
  try await machine.install("2")
  #expect(await machine.run("current") == "own")
  for name in ["node", "npm", "current"] { try machine.write("#!/bin/sh\necho account \(name)", to: machine.account.appendingPathComponent(name)) }
  for name in ["node", "npm", "current"] { #expect(await machine.run(name) == "account \(name)") }
  #expect(LinuxInstall.servicePath(login: "", unit: "u") == "/usr/local/bin:/usr/bin:/bin:%h/.local/share/u/release/commands")
}

/// An install writes only in the release it has just begun: where a link
/// stands in place of any folder or file of an earlier release, or of this one,
/// what it leads to keeps every name and its contents, and no command is taken
/// from there. So does a Node folder without a usable Node.
@Test
func theInstallFollowsNoLinkOfAnEarlierRelease() async throws {
  let links = [
    "node": "", "node/v2": "", "node/v2/bin": "bin", "node/v2/bin/node": "bin/node", "node/v2/LICENSE": "LICENSE", "node/v2/lib": "lib",
    "node/v2/lib/node_modules": "lib/node_modules", "node/v2/lib/node_modules/npm": "lib/node_modules/npm", "node.next": "",
    "release": "", "release/node": "", "release/node/bin": "bin", "release/node/bin/node": "bin/node", "release/node/LICENSE": "LICENSE",
    "release/node/archive-sha256": "archive-sha256", "release/commands": "bin", "release.next": "",
  ]
  /// What the earlier release's Node folder and the current release's hold: a
  /// Node that runs, none, or one that does not run; each beside a license.
  enum Node: CaseIterable, Sendable { case runs, missing, broken }
  @Sendable func check(_ state: Node) async throws {
    for (place, target) in links {
      let machine = NodeMachine(), outside = machine.folder.appendingPathComponent("outside"), note: Comment = "\(place), \(state)"
      defer { try? FileManager.default.removeItem(at: machine.folder) }
      let release = machine.root.appendingPathComponent("release/node")
      for folder in [machine.earlier("2"), release] {
        try machine.unpack(at: folder)
        try machine.write("sum-2", to: folder.appendingPathComponent("archive-sha256"))
      }
      // `outside` reads as any of the folders it stands in for.
      for folder in [outside, outside.appendingPathComponent("v2"), outside.appendingPathComponent("node")] {
        try machine.unpack(at: folder)
        try machine.command("outside", in: folder)
        try machine.write("sum-2", to: folder.appendingPathComponent("archive-sha256"))
        try machine.write("someone's license", to: folder.appendingPathComponent("LICENSE"))
      }
      for folder in [machine.earlier("2"), release, outside, outside.appendingPathComponent("v2"), outside.appendingPathComponent("node")] {
        let node = folder.appendingPathComponent("bin/node")
        if state == .missing { try FileManager.default.removeItem(at: node) }
        if state == .broken { try machine.write("#!/bin/sh\nexit 1", to: node) }
      }
      let link = machine.root.appendingPathComponent(place)
      try? FileManager.default.removeItem(at: link)
      try machine.link(link, to: target.isEmpty ? outside.path : outside.appendingPathComponent(target).path)
      let before = try machine.contents(outside), earlier = try machine.contents(machine.earlier)

      try await machine.install("2")
      #expect(try machine.contents(outside) == before, note)
      #expect(try machine.contents(machine.earlier) == earlier, note)
      #expect(machine.commands == ["node"], note)
      #expect(try machine.contents(release)["LICENSE"] == "license\n", note)
      // The release's Node is its own file, and runs.
      #expect(try machine.contents(release)["bin/node"]?.hasPrefix("#!/bin/sh\necho") == true, note)
      #expect(await machine.run("node")?.isEmpty == false, note)
      // Only a whole, real Node of the release before is used again.
      #expect(machine.downloads == (state == .runs && !(place.hasPrefix("release") && !["release.next", "release/commands"].contains(place)) ? 0 : 1), note)
    }
  }
  try await withThrowingTaskGroup(of: Void.self) { group in
    for state in Node.allCases { group.addTask { try await check(state) } }
    try await group.waitForAll()
  }
}

/// Someone may keep Woven's whole folder elsewhere, behind a link. An install
/// still goes there, and leaves everything beside the release as it was.
@Test
func anInstallInAFolderKeptElsewhereLeavesTheRest() async throws {
  let machine = NodeMachine(), kept = machine.folder.appendingPathComponent("disk")
  defer { try? FileManager.default.removeItem(at: machine.folder) }
  try machine.unpack(at: kept.appendingPathComponent("node/v1"))
  try machine.write("mine", to: kept.appendingPathComponent("data/notes.txt"))
  try machine.link(machine.root, to: kept.path)
  let before = try machine.contents(kept)
  try await machine.install("2")
  #expect(try machine.contents(kept).filter { $0.key.split(separator: "/").first != "release" } == before)
  #expect(await machine.run("node") == "node-v2-linux-x64")
}
