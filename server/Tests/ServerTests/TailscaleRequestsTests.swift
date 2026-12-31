import Foundation
import Synchronization
import Testing
@testable import WovenServerKit

private func address(_ last: Int) -> String {
  [100, 64, 0, last].map(String.init).joined(separator: ".")
}

/// A Tailscale whose answers a test holds back, fails or changes, on a clock
/// the test moves.
private final class HeldTailscale: Sendable {
  struct Failed: Error {}

  private struct State {
    var asked: [TailscaleQuery] = []
    var now = 0, most = 0
    var held: [CheckedContinuation<Void, Never>]? = nil
    var fails = false
    var peers: Set<String> = []
    var clock = ContinuousClock.now
  }

  private let state = Mutex(State())

  func set(peers: Set<String>) { state.withLock { $0.peers = peers } }
  func set(fails: Bool) { state.withLock { $0.fails = fails } }
  func advance(_ duration: Duration) { state.withLock { $0.clock += duration } }
  func hold() { state.withLock { $0.held = [] } }

  func release() {
    let held = state.withLock { state in
      defer { state.held = nil }
      return state.held ?? []
    }
    for one in held { one.resume() }
  }

  func releaseLast() {
    let last = state.withLock { $0.held?.popLast() }
    last?.resume()
  }

  var asked: [TailscaleQuery] { state.withLock { $0.asked } }
  var most: Int { state.withLock { $0.most } }

  func requests() -> TailscaleRequests {
    TailscaleRequests(ask: ask, now: { self.state.withLock { $0.clock } })
  }

  func tailnet(_ requests: TailscaleRequests) -> TailscaleTailnet {
    TailscaleTailnet(addresses: { [address(1)] }, requests: requests)
  }

  /// Decided when it is asked, like Tailscale's, however late it arrives.
  @Sendable private func ask(_ query: TailscaleQuery) async throws -> Data {
    let answer: Result<[String: Any], any Error> = state.withLock { state in
      state.asked.append(query)
      state.now += 1
      state.most = max(state.most, state.now)
      if state.fails { return .failure(Failed()) }
      switch query {
      case .status:
        return .success(["BackendState": "Running", "CurrentTailnet": ["MagicDNSSuffix": "example.ts.net"],
                         "Self": ["HostName": "mini", "TailscaleIPs": [address(1)]]])
      case .whois(let peer):
        guard state.peers.contains(peer) else { return .failure(TailscaleRequests.NoMatch()) }
        return .success(["Node": ["Name": "studio.example.ts.net.", "ComputedName": "studio"]])
      }
    }
    let data = Result { try JSONSerialization.data(withJSONObject: try answer.get()) }
    await withCheckedContinuation { continuation in
      let held = state.withLock { state in
        state.held?.append(continuation)
        return state.held != nil
      }
      if !held { continuation.resume() }
    }
    state.withLock { $0.now -= 1 }
    return try data.get()
  }
}

private func eventually(_ condition: () async -> Bool) async throws {
  for _ in 0..<1000 {
    if await condition() { return }
    try await Task.sleep(for: .milliseconds(5))
  }
  Issue.record("It never happened.")
}

/// However many handshakes of one machine wait, those that came while Tailscale
/// was being asked share one more request, and each is still identified.
@Test func aBurstFromOneMachineSharesItsRequests() async throws {
  let tailscale = HeldTailscale()
  tailscale.set(peers: [address(9)])
  tailscale.hold()
  let requests = tailscale.requests()
  let tailnet = tailscale.tailnet(requests)
  let callers = (0..<100).map { _ in Task { await tailnet.caller(at: address(9)) } }
  try await eventually { await requests.waitingCallers == 99 && tailscale.asked == [.status] }
  tailscale.release()
  for caller in callers { #expect(await caller.value == "studio") }
  #expect(tailscale.asked.filter { $0 == .status }.count == 2)

  tailscale.hold()
  let before = tailscale.asked.count
  let asks = (0..<100).map { _ in Task { try await requests.answer(.whois(address(9))) } }
  try await eventually { await requests.waitingCallers == 99 && tailscale.asked.count == before + 1 }
  tailscale.release()
  for ask in asks { _ = try await ask.value }
  #expect(tailscale.asked.count == before + 2)
}

/// Many machines at once are each asked about, a few at a time.
@Test func aBurstFromManyMachinesIsAskedAboutAFewAtATime() async throws {
  let tailscale = HeldTailscale()
  tailscale.set(peers: Set((10..<60).map(address)))
  tailscale.hold()
  let requests = tailscale.requests()
  let asks = (10..<60).map { peer in Task { try await requests.answer(.whois(address(peer))) } }
  try await eventually {
    await requests.waitingCallers == 50 - TailscaleRequests.limit && tailscale.asked.count == TailscaleRequests.limit
  }
  tailscale.release()
  for ask in asks { _ = try await ask.value }
  #expect(tailscale.asked.count == 50)
  #expect(tailscale.most == TailscaleRequests.limit)
}

/// A caller is judged only by what Tailscale was asked after it arrived: an
/// answer on its way for an earlier one, or given before, does not let it in.
@Test func aCallerIsNeverLetInOnAnEarlierAnswer() async throws {
  let tailscale = HeldTailscale()
  tailscale.set(peers: [address(9)])
  let requests = tailscale.requests()
  let tailnet = tailscale.tailnet(requests)
  #expect(await tailnet.caller(at: address(9)) == "studio")

  tailscale.hold()
  let first = Task { try await requests.answer(.whois(address(9))) }
  try await eventually { tailscale.asked.count == 3 }
  tailscale.set(peers: [])
  let second = Task { try await requests.answer(.whois(address(9))) }
  try await eventually { await requests.waitingCallers == 1 }
  tailscale.release()
  _ = try await first.value
  await #expect(throws: TailscaleRequests.NoMatch.self) { _ = try await second.value }
  #expect(await tailnet.caller(at: address(9)) == nil)
}

/// While Tailscale fails, callers are refused without asking it again, and
/// those already waiting are refused with the first. The pause grows to ten
/// seconds, and one answer ends it.
@Test func aFailingTailscaleIsLeftAloneForAWhile() async throws {
  let tailscale = HeldTailscale()
  tailscale.set(peers: [address(9)])
  tailscale.set(fails: true)
  tailscale.hold()
  let requests = tailscale.requests()
  let tailnet = tailscale.tailnet(requests)
  let callers = (0..<20).map { _ in Task { await tailnet.caller(at: address(9)) } }
  try await eventually { await requests.waitingCallers == 19 && tailscale.asked.count == 1 }
  tailscale.release()
  for caller in callers { #expect(await caller.value == nil) }
  #expect(tailscale.asked.count == 1)

  var asked = 1
  for pause in [1, 2, 4, 8, 10, 10] {
    tailscale.advance(.seconds(pause) - .milliseconds(1))
    #expect(await tailnet.caller(at: address(9)) == nil)
    #expect(tailscale.asked.count == asked)
    tailscale.advance(.milliseconds(1))
    #expect(await tailnet.caller(at: address(9)) == nil)
    asked += 1
    #expect(tailscale.asked.count == asked)
  }

  tailscale.set(fails: false)
  tailscale.advance(.seconds(10))
  #expect(await tailnet.caller(at: address(9)) == "studio")
}

/// An answer to a request sent before the failure arrives after it. It says
/// nothing about Tailscale now, and does not end the pause.
@Test func anAnswerFromBeforeAFailureDoesNotEndThePause() async throws {
  let tailscale = HeldTailscale()
  tailscale.set(peers: [address(9)])
  tailscale.hold()
  let requests = tailscale.requests()
  let earlier = Task { try await requests.answer(.whois(address(9))) }
  try await eventually { tailscale.asked.count == 1 }
  let failing = AsyncStream<Void>.makeStream()
  tailscale.set(fails: true)
  let failed = Task {
    defer { failing.continuation.finish() }
    return try await requests.answer(.status)
  }
  try await eventually { tailscale.asked.count == 2 }
  tailscale.releaseLast()
  for await _ in failing.stream {}
  await #expect(throws: HeldTailscale.Failed.self) { _ = try await failed.value }
  tailscale.release()
  _ = try await earlier.value
  await #expect(throws: TailscaleTailnet.Unavailable.self) { _ = try await requests.answer(.status) }
  #expect(tailscale.asked.count == 2)
}

/// A caller that is no machine of the tailnet is refused, and keeps nobody else out.
@Test func anUnknownCallerDoesNotPauseTheOthers() async throws {
  let tailscale = HeldTailscale()
  tailscale.set(peers: [address(9)])
  let tailnet = tailscale.tailnet(tailscale.requests())
  #expect(await tailnet.caller(at: address(8)) == nil)
  #expect(await tailnet.caller(at: address(9)) == "studio")
}

/// Tailscale failed, then disconnected: once it is back it is asked at once.
@Test func aReconnectedTailscaleIsAskedAtOnce() async throws {
  let tailscale = HeldTailscale()
  let addresses = Mutex([address(1)])
  let tailnet = TailscaleTailnet(addresses: { addresses.withLock { $0 } }, requests: tailscale.requests())
  tailscale.set(fails: true)
  await #expect(throws: (any Error).self) { _ = try await tailnet.machines() }
  tailscale.set(fails: false)
  await #expect(throws: TailscaleTailnet.Unavailable.self) { _ = try await tailnet.machines() }
  #expect(tailscale.asked.count == 1)
  addresses.withLock { $0 = [] }
  await #expect(throws: TailscaleTailnet.Unavailable.self) { _ = try await tailnet.machines() }
  addresses.withLock { $0 = [address(1)] }
  #expect(try await tailnet.machines().isEmpty)
  #expect(tailscale.asked.count == 2)
}

/// A Tailscale that gives this machine another address than it has is some
/// other one: it says nothing about who calls here.
@Test func aTailscaleOfAnotherAddressIsNotBelieved() async throws {
  let tailscale = HeldTailscale()
  tailscale.set(peers: [address(9)])
  let tailnet = TailscaleTailnet(addresses: { [address(2)] }, requests: tailscale.requests())
  #expect(await tailnet.caller(at: address(9)) == nil)
  await #expect(throws: TailscaleTailnet.Unavailable.self) { _ = try await tailnet.thisMachine() }

  // With no address to compare, what Tailscale says still decides.
  let unread = TailscaleTailnet(addresses: { nil }, requests: tailscale.requests())
  #expect(await unread.caller(at: address(9)) == "studio")
}

/// A server started to try something stays off the person's tailnet unless
/// told where to listen, and only a named instance may open to this machine's
/// loopback, where it lets nobody else in.
@Test func aDevelopmentServerStaysOffTheTailnet() async throws {
  #expect(try ServerCommand.network(nil, instance: nil, asked: false) == .none)
  #expect(try ServerCommand.network(nil, instance: "try", asked: false) == .none)
  #expect(try ServerCommand.network(nil, instance: nil, asked: true) == .tailscale)
  #expect(try ServerCommand.network("none", instance: nil, asked: true) == .none)
  #expect(try ServerCommand.network("loopback", instance: "try", asked: true) == .loopback)
  #expect(throws: ServerCommand.UsageError.self) { try ServerCommand.network("loopback", instance: nil, asked: true) }
  #expect(throws: ServerCommand.UsageError.self) { try ServerCommand.network("other", instance: "try", asked: true) }

  let loopback = LoopbackTailnet(port: 5000, peerPorts: [5001])
  #expect(await loopback.caller(at: "127.0.0.1") != nil)
  #expect(await loopback.caller(at: address(9)) == nil)
  #expect(try await loopback.thisMachine().host == "127.0.0.1")
  #expect(try await loopback.machines().map(\.host) == ["127.0.0.1"])
}
