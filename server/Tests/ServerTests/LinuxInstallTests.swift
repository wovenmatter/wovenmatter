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

/// A fresh install unpacks Node alone. On a machine an earlier release installed,
/// its npm goes from the Node in use and an older one, and what someone
/// installed with that npm stays and still runs.
@Test
func theInstallKeepsNodeWithoutItsNPM() async throws {
  let manager = FileManager.default
  let folder = manager.temporaryDirectory.appendingPathComponent("woven-node-\(UUID().uuidString)")
  defer { try? manager.removeItem(at: folder) }
  let root = folder.appendingPathComponent("root"), stubs = folder.appendingPathComponent("stubs")
  let archive = folder.appendingPathComponent("node.tar.gz")
  func write(_ text: String, to url: URL) throws {
    try manager.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data((text + "\n").utf8).write(to: url)
    try manager.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
  }
  func link(_ path: String, to target: String) throws {
    try manager.createSymbolicLink(atPath: path, withDestinationPath: target)
  }
  /// Node as nodejs.org packs it, and as earlier releases unpacked it.
  func unpack(at node: URL) throws {
    try write("#!/bin/sh\necho v2", to: node.appendingPathComponent("bin/node"))
    try write("license", to: node.appendingPathComponent("LICENSE"))
    try write("npm", to: node.appendingPathComponent("lib/node_modules/npm/bin/npm-cli.js"))
    try write("tar", to: node.appendingPathComponent("lib/node_modules/npm/node_modules/tar/package.json"))
    for tool in ["npm", "npx"] { try link(node.appendingPathComponent("bin/\(tool)").path, to: "../lib/node_modules/npm/bin/\(tool)-cli.js") }
  }
  let packed = folder.appendingPathComponent("packed/node-v2-linux-x64")
  try unpack(at: packed)
  let made = await ChildProcess.run("/usr/bin/env", ["tar", "-czf", archive.path, "-C", packed.deletingLastPathComponent().path, "node-v2-linux-x64"])
  try #require(made.status == 0)
  try write("""
    #!/bin/sh
    while [ $# -gt 0 ]; do [ "$1" = -o ] && cp '\(archive.path)' "$2"; shift; done
    """, to: stubs.appendingPathComponent("curl"))
  try write("#!/bin/sh\necho \"good  $1\"", to: stubs.appendingPathComponent("sha256sum"))
  let script = "set -eu\nroot=\"\(root.path)\"\n"
    + LinuxInstall.nodeStep(version: "2", name: "node-v2-linux-x64", sha256: "good", browser: "1") + "\n" + LinuxInstall.nodeCleanup
  func install() async throws {
    let result = await ChildProcess.run("/bin/sh", ["-c", script], environment: ["PATH": stubs.path + ":/usr/bin:/bin"])
    try #require(result.status == 0, "\(result.output)")
  }
  func files(_ url: URL) -> Set<String> {
    Set((manager.enumerator(atPath: url.path)?.compactMap { $0 as? String } ?? []).filter {
      !((try? manager.attributesOfItem(atPath: url.appendingPathComponent($0).path)[.type] as? FileAttributeType) == .typeDirectory)
    })
  }
  let node = root.appendingPathComponent("node/v2"), older = root.appendingPathComponent("node/v1"), oldest = root.appendingPathComponent("node/v0")
  try await install()
  #expect(files(root) == ["node/v2/bin/node", "node/v2/LICENSE"])

  try manager.removeItem(at: root)
  for each in [node, older, oldest] { try unpack(at: each) }
  for each in [node, older] {
    try write("#!/bin/sh\necho own", to: each.appendingPathComponent("lib/node_modules/@vendor/cli/cli"))
    try link(each.appendingPathComponent("bin/cli").path, to: "../lib/node_modules/@vendor/cli/cli")
  }
  try await install()
  let kept: Set<String> = ["bin/node", "LICENSE", "bin/cli", "lib/node_modules/@vendor/cli/cli"]
  #expect(files(node) == kept && files(older) == kept)
  #expect(!manager.fileExists(atPath: oldest.path))
  #expect(await ChildProcess.run(node.appendingPathComponent("bin/cli").path, []).output == "own\n")
}
