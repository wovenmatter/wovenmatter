import Foundation
import Synchronization
import Testing
@testable import WovenServerKit

/// An address Tailscale could give, put together here so the source holds none.
private func address(_ numbers: Int...) -> String {
  numbers.map(String.init).joined(separator: ".")
}

/// A stand-in for this machine's network addresses and its Tailscale, which
/// counts how often it is asked. No test asks the Tailscale of the machine it
/// runs on.
private final class StandInTailscale: Sendable {
  private struct State {
    var addresses: [String]? = ["127.0.0.1", "::1"]
    var backend = "Running"
    var given = address(100, 64, 0, 1)
    var started = 0
  }

  private let state = Mutex(State())

  var started: Int { state.withLock { $0.started } }

  /// Tailscale connects, and gives this machine that address.
  func connect(_ given: String = address(100, 64, 0, 1), backend: String = "Running") {
    state.withLock {
      $0.given = given
      $0.backend = backend
      $0.addresses = ["127.0.0.1", "::1", given]
    }
  }

  func disconnect() {
    state.withLock { $0.addresses = ["127.0.0.1", "::1"] }
  }

  func hideAddresses() {
    state.withLock { $0.addresses = nil }
  }

  var tailnet: TailscaleTailnet {
    TailscaleTailnet(addresses: { self.state.withLock { $0.addresses } }, requests: TailscaleRequests(ask: { _ in try self.status() }))
  }

  private func status() throws -> Data {
    let (backend, given) = state.withLock { state in
      state.started += 1
      return (state.backend, state.given)
    }
    return try JSONSerialization.data(withJSONObject: [
      "BackendState": backend,
      "CurrentTailnet": ["MagicDNSSuffix": "example.ts.net"],
      "Self": ["HostName": "mini", "TailscaleIPs": [given, "fd7a::1"]],
      "Peer": ["key": ["HostName": "studio", "OS": "macOS", "DNSName": "studio.example.ts.net.",
                       "TailscaleIPs": [address(100, 64, 0, 9)]]],
    ])
  }
}

/// A machine without Tailscale, or with it disconnected, has no address
/// Tailscale gives out. The server keeps looking for as long as it runs, and
/// those looks ask nothing. Once Tailscale connects, it is asked.
@Test func aMachineWithoutTailscaleAsksNothing() async throws {
  let tailscale = StandInTailscale()
  let tailnet = tailscale.tailnet
  for _ in 0..<3 {
    await #expect(throws: TailscaleTailnet.Unavailable.self) { _ = try await tailnet.thisMachine() }
    await #expect(throws: TailscaleTailnet.Unavailable.self) { _ = try await tailnet.machines() }
    await #expect(throws: TailscaleTailnet.Unavailable.self) { _ = try await tailnet.machinesToAdd() }
    #expect(await tailnet.caller(at: address(100, 64, 0, 9)) == nil)
  }
  #expect(tailscale.started == 0)

  tailscale.connect()
  #expect(try await tailnet.thisMachine().host == address(100, 64, 0, 1))
  #expect(try await tailnet.machines().map(\.name) == ["studio"])
  #expect(tailscale.started == 2)
}

/// While the address Tailscale gave is still this machine's, nothing changed:
/// this machine is not asked for again. A changed address is asked for, and so
/// is a connection after a disconnection.
@Test func thisMachineIsAskedForOnlyWhenItsAddressChanged() async throws {
  let tailscale = StandInTailscale()
  let tailnet = tailscale.tailnet
  tailscale.connect()
  for _ in 0..<3 { #expect(try await tailnet.thisMachine().host == address(100, 64, 0, 1)) }
  #expect(tailscale.started == 1)

  tailscale.connect(address(100, 64, 0, 2))
  #expect(try await tailnet.thisMachine().host == address(100, 64, 0, 2))
  #expect(try await tailnet.thisMachine().host == address(100, 64, 0, 2))
  #expect(tailscale.started == 2)

  tailscale.disconnect()
  await #expect(throws: TailscaleTailnet.Unavailable.self) { _ = try await tailnet.thisMachine() }
  #expect(tailscale.started == 2)
  tailscale.connect(address(100, 64, 0, 2))
  #expect(try await tailnet.thisMachine().host == address(100, 64, 0, 2))
  #expect(tailscale.started == 3)
}

/// The address can be there a moment before Tailscale says it is connected.
/// That answer is not kept: Tailscale is asked again at the next look.
@Test func tailscaleStillConnectingIsAskedAgain() async throws {
  let tailscale = StandInTailscale()
  let tailnet = tailscale.tailnet
  tailscale.connect(backend: "Starting")
  await #expect(throws: TailscaleTailnet.Unavailable.self) { _ = try await tailnet.thisMachine() }
  await #expect(throws: TailscaleTailnet.Unavailable.self) { _ = try await tailnet.thisMachine() }
  #expect(tailscale.started == 2)

  tailscale.connect()
  #expect(try await tailnet.thisMachine().host == address(100, 64, 0, 1))
  #expect(try await tailnet.thisMachine().host == address(100, 64, 0, 1))
  #expect(tailscale.started == 3)
}

/// When this machine's addresses cannot be read, Tailscale is asked every time.
@Test func addressesThatCannotBeReadAlwaysAskTailscale() async throws {
  let tailscale = StandInTailscale()
  let tailnet = tailscale.tailnet
  tailscale.connect()
  tailscale.hideAddresses()
  #expect(try await tailnet.thisMachine().host == address(100, 64, 0, 1))
  #expect(try await tailnet.thisMachine().host == address(100, 64, 0, 1))
  #expect(try await tailnet.machines().count == 1)
  #expect(tailscale.started == 3)
}

@Test func onlyTheSharedAddressSpaceIsTakenForTailscale() {
  #expect(TailscaleTailnet.givenByTailscale(address(100, 64, 0, 1)))
  #expect(TailscaleTailnet.givenByTailscale(address(100, 127, 255, 254)))
  #expect(!TailscaleTailnet.givenByTailscale(address(100, 63, 0, 1)))
  #expect(!TailscaleTailnet.givenByTailscale(address(100, 128, 0, 1)))
  #expect(!TailscaleTailnet.givenByTailscale(address(10, 64, 0, 1)))
  #expect(!TailscaleTailnet.givenByTailscale("127.0.0.1"))
  #expect(!TailscaleTailnet.givenByTailscale("::1"))
  #expect(!TailscaleTailnet.givenByTailscale("fd7a::1"))
  #expect(!TailscaleTailnet.givenByTailscale("100.64"))
}

/// This machine's addresses can be read, and the loopback one is among them.
@Test func thisMachinesOwnAddressesAreRead() throws {
  let own = try #require(TailscaleTailnet.ownAddresses())
  #expect(own.contains("127.0.0.1"))
}
