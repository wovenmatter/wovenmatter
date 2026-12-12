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

  // Staging alone cannot establish which process took over.
  let output = "\(LinuxInstall.marker)node\n\(LinuxInstall.marker)starting\nmachine-a\n"
  #expect(output.split(separator: "\n").compactMap { LinuxInstall.stage(marked: String($0)) } == [.node, .starting])
  #expect(throws: LinuxInstall.Failure.self) { try install.activation(output, on: target) }
  let process = UUID().uuidString
  #expect(throws: LinuxInstall.Failure.self) { try install.activation("machine-b \(process)", on: target) }
  #expect(try install.activation("machine-a \(process)\n", on: target)
          == LinuxInstall.Activation(machineID: "machine-a", serverID: process, appVersion: "0"))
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
/// resources without its Node, npm, tests or any Claude engine package, while
/// the packages' own lib and .bin folders stay.
@Test
func installSendsTheServerWithThisMacsResources() async throws {
  let folder = FileManager.default.temporaryDirectory.appendingPathComponent("woven-payload-\(UUID().uuidString)")
  defer { try? FileManager.default.removeItem(at: folder) }
  let bundle = folder.appendingPathComponent("linux-server"), resources = folder.appendingPathComponent("Resources")
  let files = ["woven-server", "default-agent/bin/node", "default-agent/lib/npm/bin/npm-cli.js", "default-agent/test/a.mjs",
               "default-agent/src/main.mjs", "default-agent/node_modules/a/lib/index.js", "default-agent/node_modules/.bin/a",
               "default-agent/node_modules/@anthropic-ai/claude-agent-sdk/sdk.mjs",
               "default-agent/node_modules/@anthropic-ai/claude-agent-sdk-darwin-arm64/claude",
               "bots/src/cli.ts", "bots/test/a.ts", "harnesses/catalog.json"]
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
                   "bots/src/cli.ts", "harnesses/catalog.json"])
}
#endif

/// Exercise the SSH activation transaction in a temporary HOME. systemctl,
/// flock, /proc and sleeping are all stand-ins, including on a Mac.
@Test(arguments: ["success", "stale", "busy", "startup", "timeout", "wrongPID", "wrongRelease", "wrongExecutable",
                  "slowConversion", "interrupted", "stopped", "unlinked", "downlevel"])
func linuxInstallVerifiesTheServingProcessAndRestoresFailedReplacements(_ scenario: String) async throws {
  let home = FileManager.default.temporaryDirectory.appendingPathComponent("woven-activation-\(UUID().uuidString)")
  defer { try? FileManager.default.removeItem(at: home) }
  let install = LinuxInstall(bundle: home, instance: "check", port: 0, appVersion: "target", standIn: false)
  let script = install.activationScript(unitText: "updated", receipt: "new", nodeFolder: "node/new", machineID: "machine",
                                        admission: ["stopped", "unlinked", "downlevel"].contains(scenario) ? .requireStopped : .checked)
    .replacingOccurrences(of: "/proc/$pid/exe", with: "$HOME/proc/$pid/exe")
  let setup = """
    set -eu
    export HOME=\(LinuxInstall.quoted(home.path))
    scenario=\(scenario)
    root="$HOME/.local/share/woven-server-check"
    mkdir -p "$root/data" "$root/release" "$root/release.next" "$root/node/old" "$root/node/new" "$HOME/.config/systemd/user" "$HOME/proc/7"
    echo original > "$root/release/woven-server"
    echo candidate > "$root/release.next/woven-server"
    echo new > "$root/release.next/staged"
    if [ "$scenario" = stale ]; then echo other > "$root/release.next/staged"; fi
    echo original > "$HOME/.config/systemd/user/woven-server-check.service"
    if [ "$scenario" = downlevel ]; then echo 'ExecStart=server --app-version zzz' > "$HOME/.config/systemd/user/woven-server-check.service"; fi
    echo machine > "$root/data/machine-id"
    echo retained > "$root/data/library.sqlite"
    echo '7 target stale' > "$root/data/server-ready"
    flock() { [ "$scenario" != busy ]; }
    sleep() { :; }
    systemctl() {
      echo "$2" >> "$HOME/actions"
      case "$2" in
        show)
          if [ "$5" = SubState ]; then
            if [ "$scenario" = unlinked ]; then echo running; else echo dead; fi
          elif [ "$(cat release/woven-server)" = original ]; then echo 0
          else echo 7; fi ;;
        restart)
          if [ "$(cat release/woven-server)" = original ]; then echo recovered >> "$HOME/actions"; return 0; fi
          pid=7
          release=target
          case "$scenario" in
            startup) return 1 ;;
            slowConversion) touch data/server-opening; echo converted > data/library.sqlite; return 0 ;;
            interrupted) exec 2>&-; return 1 ;;
            timeout) return 0 ;;
            wrongPID) pid=8 ;;
            wrongRelease) release=other ;;
          esac
          if [ "$scenario" != wrongExecutable ]; then ln release/woven-server "$HOME/proc/7/exe"; fi
          echo "$pid $release instance" > data/server-ready ;;
      esac
    }
    """
  let result = await ChildProcess.run("/bin/sh", ["-c", setup + "\n" + script], mergeErrors: false)
  func read(_ path: String) throws -> String { try String(contentsOf: home.appendingPathComponent(path), encoding: .utf8) }
  let root = ".local/share/woven-server-check/"
  let success = scenario == "success" || scenario == "stopped"
  if scenario == "slowConversion" {
    #expect(result.status != 0)
    #expect(try read(root + "data/library.sqlite") == "converted\n")
    #expect(try read(root + "release/woven-server") == "candidate\n")
    #expect(try !read("actions").contains("recovered"))
    return
  }
  if scenario == "unlinked" || scenario == "downlevel" {
    #expect(result.status != 0)
    #expect(try !read("actions").contains("stop"))
    return
  }
  #expect((result.status == 0) == success, "\(result.errors)")
  #expect(try read(root + "data/library.sqlite") == "retained\n")
  #expect(try read(root + "release/woven-server") == (success ? "candidate\n" : "original\n"))
  #expect(try read(".config/systemd/user/woven-server-check.service") == (success ? "updated\n" : "original\n"))
  if success {
    #expect(result.output == "machine instance\n")
  } else if scenario == "busy" || scenario == "stale" {
    #expect(!FileManager.default.fileExists(atPath: home.appendingPathComponent("actions").path))
  } else {
    #expect(try read("actions").hasSuffix("recovered\n"))
    #expect(FileManager.default.fileExists(atPath: home.appendingPathComponent(root + "node/old").path))
  }
}

@Test(.timeLimit(.minutes(1)))
func activationRequiresTheExpectedProcessAndReleaseOnTheTailnet() async throws {
  let folder = FileManager.default.temporaryDirectory.appendingPathComponent("woven-activation-\(UUID().uuidString)")
  let local = try await Library.open(folder: folder.appendingPathComponent("local"), machineName: "Mac")
  let tailnet = StandInTailnet()
  var options = WovenServer.Options(dataFolder: folder.appendingPathComponent("remote"), socketPath: nil,
                                   listen: ("127.0.0.1", 0), appVersion: "release", machineName: "Box",
                                   tailnet: StandInTailnet(), runtimes: [StandInRuntime()])
  options.secretStore = FileSecretStore(file: folder.appendingPathComponent("secrets.json"))
  let remote = try await WovenServer.start(options)
  let peers = PeerSync(library: local, tailnet: tailnet,
                       hello: Hello(role: .server, machine: Machine(id: local.machineID, name: "Mac"),
                                    appVersion: "release", libraryShape: remote.hello.libraryShape),
                       interval: .seconds(3600))
  let id = remote.machineID
  let launched = LinuxInstall.Activation(machineID: id, serverID: try #require(remote.hello.serverID), appVersion: "release")
  #expect(await !peers.hasActivated(launched))
  tailnet.setMachines([TailnetMachine(name: "Box", host: "127.0.0.1", port: try #require(remote.port))])
  #expect(await peers.waitForServer(of: id, timeout: .seconds(10), activation: launched))
  #expect(await !peers.hasActivated(.init(machineID: id, serverID: "previous", appVersion: "release")))
  #expect(await !peers.hasActivated(.init(machineID: id, serverID: launched.serverID, appVersion: "wrong")))
  await peers.stop()
  await remote.stop()
  await local.close()
  try? FileManager.default.removeItem(at: folder)
}

@Test
func remoteMacUpdateRequiresANewerReleaseFromANewProcessOnTheSameMachine() {
  func hello(_ release: String, process: String, id: String = "mac") -> Hello {
    Hello(role: .server, machine: Machine(id: id, name: "Mac"), appVersion: release, serverID: process)
  }
  let before = hello("1.8", process: "old")
  #expect(!hello("1.10", process: "old").confirmsUpdate(of: before, expecting: "1.10"))
  #expect(!hello("1.8", process: "new").confirmsUpdate(of: before, expecting: nil))
  #expect(!hello("1.9", process: "new").confirmsUpdate(of: before, expecting: "1.10"))
  #expect(!hello("1.10", process: "new", id: "different").confirmsUpdate(of: before, expecting: "1.10"))
  #expect(hello("1.10", process: "new").confirmsUpdate(of: before, expecting: "1.10"))
  #expect(hello("1.11", process: "new").confirmsUpdate(of: before, expecting: "1.10"))
}
