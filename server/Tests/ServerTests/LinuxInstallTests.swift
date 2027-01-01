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

/// A stand-in Linux machine's Node folders. `install` runs the install's own
/// steps for Node `version`, from unpacking it to cleaning up, with stand-ins
/// for curl and sha256sum.
private struct NodeMachine {
  let folder = FileManager.default.temporaryDirectory.appendingPathComponent("woven-node-\(UUID().uuidString)").resolvingSymlinksInPath()
  var home: URL { folder.appendingPathComponent("home") }
  var root: URL { home.appendingPathComponent(".local/share/woven-server") }
  func node(_ version: String) -> URL { root.appendingPathComponent("node/v\(version)") }

  func write(_ text: String, to url: URL) throws {
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data((text + "\n").utf8).write(to: url)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
  }
  func link(_ url: URL, to target: String) throws {
    try FileManager.default.createSymbolicLink(atPath: url.path, withDestinationPath: target)
  }

  /// Node with its npm, as nodejs.org packs it and earlier releases unpacked it:
  /// the license is the newest file.
  func unpack(at node: URL) throws {
    try write("#!/bin/sh\necho \(node.lastPathComponent)", to: node.appendingPathComponent("bin/node"))
    let npm = node.appendingPathComponent("lib/node_modules/npm")
    try write("npm", to: npm.appendingPathComponent("bin/npm-cli.js"))
    try write("{\n  \"version\": \"1.0.0\",\n  \"name\": \"npm\",\n  \"bin\": {}\n}", to: npm.appendingPathComponent("package.json"))
    try write("tar", to: npm.appendingPathComponent("node_modules/tar/package.json"))
    for tool in ["npm", "npx"] { try link(node.appendingPathComponent("bin/\(tool)"), to: "../lib/node_modules/npm/bin/\(tool)-cli.js") }
    for path in [""] + (FileManager.default.enumerator(atPath: npm.path)?.compactMap { $0 as? String } ?? []) {
      try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_790_000_000)],
                                            ofItemAtPath: npm.appendingPathComponent(path).path)
    }
    try write("license", to: node.appendingPathComponent("LICENSE"))
    try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_790_000_010)],
                                          ofItemAtPath: node.appendingPathComponent("LICENSE").path)
  }
  /// A command installed with that npm.
  func command(_ name: String, in node: URL, _ script: String = "#!/bin/sh\necho own") throws {
    try write(script, to: node.appendingPathComponent("lib/node_modules/@vendor/\(name)/cli"))
    try link(node.appendingPathComponent("bin/\(name)"), to: "../lib/node_modules/@vendor/\(name)/cli")
  }

  func install(_ version: String) async throws {
    let name = "node-v\(version)-linux-x64", archive = folder.appendingPathComponent("node.tar.gz"), stubs = folder.appendingPathComponent("stubs")
    try? FileManager.default.removeItem(at: folder.appendingPathComponent("packed"))
    let packed = folder.appendingPathComponent("packed/\(name)")
    try unpack(at: packed)
    let made = await ChildProcess.run("/usr/bin/env", ["tar", "-czf", archive.path, "-C", packed.deletingLastPathComponent().path, name])
    try #require(made.status == 0)
    try write("#!/bin/sh\nwhile [ $# -gt 0 ]; do [ \"$1\" = -o ] && cp '\(archive.path)' \"$2\"; shift; done", to: stubs.appendingPathComponent("curl"))
    try write("#!/bin/sh\necho \"good  $1\"", to: stubs.appendingPathComponent("sha256sum"))
    // As the install does: a new release beside the old one, which it replaces once the server has stopped.
    let script = """
      set -eu
      root="\(root.path)"
      mkdir -p "$root/release.next"
      \(LinuxInstall.nodeStep(version: version, name: name, sha256: "good", browser: "1"))
      \(LinuxInstall.nodeFolders)
      \(LinuxInstall.olderCommands)
      rm -rf "$root/release"
      mv "$root/release.next" "$root/release"
      \(LinuxInstall.nodeCleanup)
      echo finished
      """
    let result = await ChildProcess.run("/bin/sh", ["-c", script], environment: ["PATH": stubs.path + ":/usr/bin:/bin"])
    try #require(result.status == 0 && result.output.hasSuffix("finished\n"), "\(result.output)")
  }

  /// What `command` prints when the service for Node `version` runs it by name; nil when it is not found.
  func run(_ command: String, _ version: String) async -> String? {
    let path = LinuxInstall.servicePath(login: "/usr/bin:/bin", unit: "woven-server", nodeVersion: version)
      .replacingOccurrences(of: "%h", with: home.path)
    let result = await ChildProcess.run("/bin/sh", ["-c", "command -v \(command) >/dev/null || exit 9; \(command)"], environment: ["PATH": path])
    return result.status == 9 ? nil : result.output.trimmingCharacters(in: .whitespacesAndNewlines)
  }

  /// Every file and link below `url`.
  func files(_ url: URL) -> Set<String> {
    Set((FileManager.default.enumerator(atPath: url.path)?.compactMap { $0 as? String } ?? []).filter {
      let type = try? FileManager.default.attributesOfItem(atPath: url.appendingPathComponent($0).path)[.type] as? FileAttributeType
      return type != .typeDirectory
    })
  }
}

private let nodeAlone: Set<String> = ["bin/node", "LICENSE"]

/// A fresh install unpacks Node alone. On a machine an earlier release installed,
/// its npm goes from the Node in use, and an older Node with nothing else goes whole.
@Test
func theInstallKeepsNodeWithoutItsNPM() async throws {
  let machine = NodeMachine()
  defer { try? FileManager.default.removeItem(at: machine.folder) }
  try await machine.install("2")
  #expect(machine.files(machine.root) == ["node/v2/bin/node", "node/v2/LICENSE"])

  try FileManager.default.removeItem(at: machine.root)
  for version in ["2", "1.9", "1.10"] { try machine.unpack(at: machine.node(version)) }
  try await machine.install("2")
  #expect(machine.files(machine.root) == ["node/v2/bin/node", "node/v2/LICENSE"])
  #expect(!FileManager.default.fileExists(atPath: machine.node("1.9").path) && !FileManager.default.fileExists(atPath: machine.node("1.10").path))
  #expect(!FileManager.default.fileExists(atPath: machine.node("2").appendingPathComponent("lib").path))
}

/// A command someone installed with the npm of an earlier release keeps
/// working by name after the Node in use changes, on that Node, and brings back
/// neither the older Node nor its npm.
@Test
func aCommandInstalledInAnOlderNodeIsStillFound() async throws {
  let machine = NodeMachine()
  defer { try? FileManager.default.removeItem(at: machine.folder) }
  for version in ["1.9", "1.10", "2"] { try machine.unpack(at: machine.node(version)) }
  try machine.command("older", in: machine.node("1.9"), "#!/usr/bin/env node")
  try machine.command("both", in: machine.node("1.9"), "#!/bin/sh\necho 1.9")
  try machine.command("both", in: machine.node("1.10"), "#!/bin/sh\necho 1.10")
  try machine.command("current", in: machine.node("2"))
  try machine.link(machine.node("1.9").appendingPathComponent("bin/nodejs"), to: "node")
  try machine.link(machine.node("1.9").appendingPathComponent("bin/pn"), to: "../lib/node_modules/npm/bin/npm-cli.js")

  try await machine.install("2")
  #expect(await machine.run("current", "2") == "own")
  #expect(await machine.run("older", "2") == "v2")
  #expect(await machine.run("both", "2") == "1.10")
  #expect(await machine.run("node", "2") == "v2")
  for gone in ["npm", "npx", "nodejs", "pn"] { #expect(await machine.run(gone, "2") == nil) }
  #expect(machine.files(machine.node("1.10")) == nodeAlone.union(["bin/both", "lib/node_modules/@vendor/both/cli"]))

  // The next version: what was current is older now.
  try await machine.install("3")
  #expect(await machine.run("current", "3") == "own")
  #expect(await machine.run("older", "3") == "node-v3-linux-x64")
  #expect(await machine.run("npm", "3") == nil)
}

/// The cleanup removes only what an earlier release unpacked: nothing reached
/// through a link, and nothing someone put there or changed.
@Test
func theInstallLeavesWhatItDidNotUnpack() async throws {
  let manager = FileManager.default
  /// Installs Node 2 with what `prepare` makes, and returns what was in and outside Woven's folder before and after.
  func check(_ prepare: (NodeMachine, _ outside: URL) throws -> Void) async throws -> (machine: NodeMachine, outsideKept: Bool) {
    let machine = NodeMachine(), outside = machine.folder.appendingPathComponent("outside")
    try machine.unpack(at: outside.appendingPathComponent("v1"))
    try manager.createDirectory(at: outside.appendingPathComponent("empty/node_modules"), withIntermediateDirectories: true)
    try manager.createDirectory(at: machine.root.appendingPathComponent("node"), withIntermediateDirectories: true)
    try prepare(machine, outside)
    let before = machine.files(outside)
    try await machine.install("2")
    #expect(await machine.run("node", "2")?.isEmpty == false)
    return (machine, machine.files(outside).isSuperset(of: before)
              && manager.fileExists(atPath: outside.appendingPathComponent("empty/node_modules").path))
  }

  // Links in place of each folder on the way to the npm.
  let node = try await check { machine, outside in
    try manager.removeItem(at: machine.root.appendingPathComponent("node"))
    try machine.link(machine.root.appendingPathComponent("node"), to: outside.path)
  }
  let version = try await check { machine, outside in try machine.link(machine.node("1"), to: outside.appendingPathComponent("v1").path) }
  let lib = try await check { machine, outside in
    for name in ["1", "2"] {
      try machine.unpack(at: machine.node(name))
      try manager.removeItem(at: machine.node(name).appendingPathComponent("lib"))
      try machine.link(machine.node(name).appendingPathComponent("lib"), to: outside.appendingPathComponent(name == "1" ? "v1/lib" : "empty").path)
    }
  }
  let modules = try await check { machine, outside in
    try machine.unpack(at: machine.node("2"))
    try manager.removeItem(at: machine.node("2").appendingPathComponent("lib/node_modules"))
    try machine.link(machine.node("2").appendingPathComponent("lib/node_modules"), to: outside.appendingPathComponent("v1/lib/node_modules").path)
  }
  let npm = try await check { machine, outside in
    try machine.unpack(at: machine.node("2"))
    try manager.removeItem(at: machine.node("2").appendingPathComponent("lib/node_modules/npm"))
    try machine.link(machine.node("2").appendingPathComponent("lib/node_modules/npm"), to: outside.appendingPathComponent("v1/lib/node_modules/npm").path)
  }
  // The links themselves are someone's too, and no command behind one joins the search path.
  for each in [node, version, lib, modules, npm] {
    defer { try? manager.removeItem(at: each.machine.folder) }
    #expect(each.outsideKept)
  }
  #expect(!version.machine.files(version.machine.root).contains { $0.hasPrefix("release/commands/") })

  // Files of someone's own, and an npm they changed.
  let own = try await check { machine, _ in
    try machine.write("mine", to: machine.root.appendingPathComponent("node/notes/a.txt"))
    try machine.write("mine", to: machine.root.appendingPathComponent("node/v1-backup/bin/node"))
    try machine.write("mine", to: machine.root.appendingPathComponent("node/v0/a.txt"))
    try machine.unpack(at: machine.node("1"))
    try machine.write("mine", to: machine.node("1").appendingPathComponent("a.txt"))
    try machine.unpack(at: machine.node("1.1"))
    try machine.write("mine", to: machine.node("1.1").appendingPathComponent("lib/node_modules/npm/a.txt"))
    try machine.unpack(at: machine.node("1.2"))
    try machine.write("{\n  \"name\": \"other\",\n}", to: machine.node("1.2").appendingPathComponent("lib/node_modules/npm/package.json"))
  }
  defer { try? manager.removeItem(at: own.machine.folder) }
  let kept = own.machine.files(own.machine.root.appendingPathComponent("node"))
  #expect(kept.isSuperset(of: ["notes/a.txt", "v1-backup/bin/node", "v0/a.txt", "v1/a.txt", "v1/bin/node", "v1.1/lib/node_modules/npm/a.txt",
                               "v1.1/lib/node_modules/npm/bin/npm-cli.js", "v1.1/bin/npm", "v1.2/lib/node_modules/npm/package.json"]))
  // Only the npm nobody changed is gone, and the one that stays is not found by name.
  #expect(!kept.contains { $0.hasPrefix("v1/lib/") })
  #expect(await own.machine.run("npm", "2") == nil)
}
