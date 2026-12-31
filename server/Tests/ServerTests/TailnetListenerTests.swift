import Foundation
import Synchronization
import Testing
import WovenProtocol
@testable import WovenServerKit

private let loopback = TailnetMachine(name: "mini", host: "127.0.0.1", port: 0)

/// A server that follows Tailscale for its tailnet address, as `--listen auto` does.
private func startFollowing(name: String, tailnet: any Tailnet, port: Int = 0,
                            look: Duration = .seconds(3600)) async throws -> (WovenServer, String) {
  let folder = FileManager.default.temporaryDirectory.appendingPathComponent("woven-server-\(UUID().uuidString)")
  let socket = "/tmp/wvt-\(UUID().uuidString.prefix(8)).sock"
  var options = WovenServer.Options(
    dataFolder: folder, socketPath: socket, listen: nil, appVersion: "test", machineName: name,
    tailnet: tailnet, runtimes: [StandInRuntime()], discoveryInterval: .seconds(3600))
  options.tailnetPort = port
  options.tailnetLookInterval = look
  options.secretStore = FileSecretStore(file: folder.appendingPathComponent("secrets.json"))
  return (try await WovenServer.start(options), socket)
}

private func startFixed(name: String, tailnet: StandInTailnet) async throws -> (WovenServer, String) {
  let folder = FileManager.default.temporaryDirectory.appendingPathComponent("woven-server-\(UUID().uuidString)")
  let socket = "/tmp/wvt-\(UUID().uuidString.prefix(8)).sock"
  var options = WovenServer.Options(
    dataFolder: folder, socketPath: socket, listen: ("127.0.0.1", 0), appVersion: "test", machineName: name,
    tailnet: tailnet, runtimes: [StandInRuntime()], discoveryInterval: .seconds(3600))
  options.secretStore = FileSecretStore(file: folder.appendingPathComponent("secrets.json"))
  return (try await WovenServer.start(options), socket)
}

/// A UI following that server's machine list. The list is sent only while the UI is kept.
private func machineList(at socket: String) async throws
  -> (ui: Client, reply: [MachineStatus], events: AsyncThrowingStream<[MachineStatus], any Error>) {
  let ui = Client(transport: try await connectWebSocket(.unix(path: socket)))
  _ = try await ui.open(Hello(role: .ui, machine: Machine(id: "ui", name: "UI"), appVersion: "test"))
  let machines = try await ui.subscribe(SubscribeMachines())
  return (ui, machines.reply, machines.events)
}

/// Waits for the next machine list in which `check` holds for that machine.
private func next(_ events: AsyncThrowingStream<[MachineStatus], any Error>, _ id: String,
                  _ check: (MachineStatus?) -> Bool) async throws -> MachineStatus? {
  for try await statuses in events {
    let machine = statuses.first { $0.machine.id == id }
    if check(machine) { return machine }
  }
  return nil
}

/// A free TCP port: one a listener had, stopped.
private func freePort() async throws -> Int {
  let listener = try await Listener.start(.tcp(host: "127.0.0.1", port: 0)) { transport, _ in transport.close() }
  let port = try #require(listener.port)
  await listener.stop()
  return port
}

/// A Mac's server starts at login, often before Tailscale has an address. It
/// starts anyway, and listens for the other machines as soon as Tailscale
/// connects: another machine then links to it and shows it online, and its
/// own UI is told where it listens.
@Test(.timeLimit(.minutes(1)))
func aServerStartedBeforeTailscaleConnectsListensOnceItDoes() async throws {
  let tailnetMini = StandInTailnet(this: nil), tailnetStudio = StandInTailnet()
  let (mini, miniSocket) = try await startFollowing(name: "Mini", tailnet: tailnetMini)
  let (studio, studioSocket) = try await startFixed(name: "Studio", tailnet: tailnetStudio)
  defer { mini.stopLater(); studio.stopLater() }
  #expect(await mini.address == nil)
  let own = try await machineList(at: miniSocket)
  #expect(own.reply.map(\.address) == [nil])

  tailnetMini.setThisMachine(loopback)
  await mini.discoverMachines()
  let address = try #require(await mini.address)
  #expect(address.host == "127.0.0.1")
  #expect(try await next(own.events, mini.machineID) { $0?.address == "127.0.0.1" } != nil)

  let seen = try await machineList(at: studioSocket)
  tailnetStudio.setMachines([TailnetMachine(name: "mini", host: address.host, port: address.port)])
  await studio.discoverMachines()
  let online = try await next(seen.events, mini.machineID) { $0?.online == true }
  #expect(online?.address == "127.0.0.1" && online?.port == address.port)
  withExtendedLifetime((own.ui, seen.ui)) {}
}

/// Two development instances on one Mac link over its loopback, without Tailscale.
@Test(.timeLimit(.minutes(1)))
func developmentInstancesLinkOverTheLoopback() async throws {
  let (mini, _) = try await startFollowing(name: "Mini", tailnet: LoopbackTailnet(port: 0, peerPorts: []))
  let port = try #require(await mini.address?.port)
  let (studio, studioSocket) = try await startFollowing(name: "Studio", tailnet: LoopbackTailnet(port: 0, peerPorts: [port]))
  defer { mini.stopLater(); studio.stopLater() }
  let seen = try await machineList(at: studioSocket)
  var linked = seen.reply.first { $0.machine.id == mini.machineID && $0.online }
  if linked == nil { linked = try await next(seen.events, mini.machineID) { $0?.online == true } }
  // What a device in the Simulator is told of the second instance.
  #expect(linked?.address == "127.0.0.1" && linked?.port == port)
  #expect(await studio.address?.host == "127.0.0.1")
  withExtendedLifetime(seen.ui) {}
}

/// While Tailscale is disconnected nothing listens for other machines, and
/// the machine's own UI shows no address. When it connects again the server
/// listens on the same port again, and a machine that was waiting links.
@Test(.timeLimit(.minutes(1)))
func aServerListensOnlyWhileTailscaleIsConnected() async throws {
  let port = try await freePort()
  let tailnetMini = StandInTailnet(this: loopback), tailnetStudio = StandInTailnet()
  let (mini, miniSocket) = try await startFollowing(name: "Mini", tailnet: tailnetMini, port: port)
  let (studio, studioSocket) = try await startFixed(name: "Studio", tailnet: tailnetStudio)
  defer { mini.stopLater(); studio.stopLater() }
  // Connected at the start: it listens before the start returns.
  #expect(await mini.address?.port == port)
  let own = try await machineList(at: miniSocket)
  #expect(own.reply.map(\.address) == ["127.0.0.1"])

  tailnetMini.setThisMachine(nil)
  await mini.discoverMachines()
  #expect(await mini.address == nil)
  #expect(try await next(own.events, mini.machineID) { $0 != nil && $0?.address == nil } != nil)
  await #expect(throws: (any Error).self) { _ = try await connectWebSocket(.tcp(host: "127.0.0.1", port: port)) }

  // The other machine looks for it meanwhile, and waits between attempts.
  let seen = try await machineList(at: studioSocket)
  tailnetStudio.setMachines([TailnetMachine(name: "mini", host: "127.0.0.1", port: port)])
  await studio.discoverMachines()

  tailnetMini.setThisMachine(loopback)
  await mini.discoverMachines()
  #expect(await mini.address?.port == port)
  await studio.retryMachinesNow()
  #expect(try await next(seen.events, mini.machineID) { $0?.online == true } != nil)
  withExtendedLifetime((own.ui, seen.ui)) {}
}

/// A machine back on the tailnet shows online on the others within seconds,
/// with nothing asking either server to look: it notices by itself, reaches
/// for the others at once, and one that hears from it links back without
/// waiting for its own next attempt.
@Test(.timeLimit(.minutes(1)))
func aMachineBackOnTheTailnetIsLinkedAtOnce() async throws {
  let port = try await freePort()
  let tailnetMini = StandInTailnet(this: nil), tailnetStudio = StandInTailnet()
  let (mini, _) = try await startFollowing(name: "Mini", tailnet: tailnetMini, port: port, look: .milliseconds(50))
  let (studio, studioSocket) = try await startFixed(name: "Studio", tailnet: tailnetStudio)
  defer { mini.stopLater(); studio.stopLater() }
  let studioAddress = try #require(await studio.address)
  let seen = try await machineList(at: studioSocket)

  // The Studio looks for the Mini, which does not listen. It tries at once,
  // after one second and after three, and would next try after seven.
  tailnetStudio.setMachines([TailnetMachine(name: "mini", host: "127.0.0.1", port: port)])
  await studio.discoverMachines()
  try await Task.sleep(for: .milliseconds(3500))

  // Tailscale connects on the Mini, and it can see the Studio again.
  let clock = ContinuousClock()
  let connected = clock.now
  tailnetMini.setMachines([TailnetMachine(name: "studio", host: studioAddress.host, port: studioAddress.port)])
  tailnetMini.setThisMachine(loopback)
  #expect(try await next(seen.events, mini.machineID) { $0?.online == true } != nil)
  #expect(clock.now - connected < .milliseconds(2500))
  withExtendedLifetime(seen.ui) {}
}

/// The sockets a test's listener opened, in order.
private final class Opened: Sendable {
  private let sockets = Mutex<[(host: String, socket: Listener)]>([])
  var hosts: [String] { sockets.withLock { $0.map(\.host) } }
  var last: Listener? { sockets.withLock { $0.last?.socket } }
  subscript(index: Int) -> Listener { sockets.withLock { $0[index].socket } }

  /// Opens on the loopback address, whatever tailnet address was asked for.
  func open(_ host: String, _ port: Int) async throws -> Listener {
    let socket = try await Listener.start(.tcp(host: "127.0.0.1", port: port)) { transport, _ in transport.close() }
    sockets.withLock { $0.append((host, socket)) }
    return socket
  }
}

/// Tailscale gives the machine another address: the socket on the old one is
/// closed and one is opened on the new.
@Test(.timeLimit(.minutes(1)))
func theListenerMovesWhenTheTailnetAddressChanges() async throws {
  let tailnet = StandInTailnet(this: TailnetMachine(name: "mini", host: "first-address"))
  let opened = Opened()
  let listener = TailnetListener(tailnet: tailnet, port: 0, interval: .seconds(3600), log: { _ in })
  await listener.start { try await opened.open($0, $1) }
  #expect(await listener.address?.host == "first-address")

  tailnet.setThisMachine(TailnetMachine(name: "mini", host: "second-address"))
  await listener.lookNow()
  #expect(opened.hosts == ["first-address", "second-address"])
  #expect(await listener.address?.host == "second-address")
  #expect(!opened[0].isOpen && opened[1].isOpen)

  // Nothing changed: the same socket stays.
  await listener.lookNow()
  #expect(opened.hosts.count == 2)
  await listener.stop()
  #expect(!opened[1].isOpen)
  #expect(await listener.address == nil)
}

/// A socket that ended by itself while Tailscale stayed connected is opened
/// again at the next look, so the machine does not stay unreachable.
@Test(.timeLimit(.minutes(1)))
func aListenerThatEndedIsOpenedAgain() async throws {
  let tailnet = StandInTailnet(this: TailnetMachine(name: "mini", host: "first-address"))
  let opened = Opened()
  let lines = Mutex<[String]>([])
  let listener = TailnetListener(tailnet: tailnet, port: 0, interval: .seconds(3600),
                                 log: { line in lines.withLock { $0.append(line) } })
  await listener.start { try await opened.open($0, $1) }
  await opened[0].stop()
  #expect(!opened[0].isOpen)

  await listener.lookNow()
  #expect(opened.hosts.count == 2 && opened[1].isOpen)

  // What it says, once each: where it listens, and when Tailscale goes.
  tailnet.setThisMachine(nil)
  await listener.lookNow()
  await listener.lookNow()
  #expect(lines.withLock { $0 }.filter { $0.hasPrefix("Tailscale is not connected") }.count == 1)
  #expect(lines.withLock { $0 }.filter { $0.hasPrefix("listening for other machines on first-address:") }.count == 2)
  await listener.stop()
}

/// It looks again by itself at every interval, with nothing asking it to.
@Test(.timeLimit(.minutes(1)))
func theListenerLooksAgainAtEveryInterval() async throws {
  let tailnet = StandInTailnet(this: nil)
  let opened = Opened()
  let listener = TailnetListener(tailnet: tailnet, port: 0, interval: .milliseconds(50), log: { _ in })
  await listener.start { try await opened.open($0, $1) }
  #expect(await listener.address == nil)

  let changes = await listener.changes()
  tailnet.setThisMachine(TailnetMachine(name: "mini", host: "first-address"))
  for await _ in changes { break }
  #expect(await listener.address?.host == "first-address")
  await listener.stop()
}
