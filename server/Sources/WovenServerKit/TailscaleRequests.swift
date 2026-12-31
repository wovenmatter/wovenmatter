import Foundation

/// What the server asks of the local Tailscale. Both only read.
enum TailscaleQuery: Hashable, Sendable {
  /// This machine, its tailnet and the tailnet's other machines.
  case status
  /// The machine at an address.
  case whois(String)
}

/// A reply of the local Tailscale: JSON, which nothing changes once it is read.
struct TailscaleReply: @unchecked Sendable {
  let object: [String: Any]

  init(_ data: Data) throws {
    guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
      throw TailscaleTailnet.Unavailable(description: "Tailscale did not report its status.")
    }
    self.object = object
  }

  subscript(_ key: String) -> Any? { object[key] }
}

/// The one way to the local Tailscale, so that many callers at once cannot
/// become as many requests.
///
/// - Callers asking the same thing share a request, but only one that has not
///   been sent yet: all who arrive while one is under way share the next. So
///   every answer was asked for after its caller arrived: none is kept, and
///   none is handed to a caller that came later.
/// - At most `limit` requests are under way. The others wait their turn.
/// - After a failure nothing is asked for a second, then for twice as long
///   each time up to `longestPause`. Meanwhile, and for those already
///   waiting, every ask fails: nobody is let in on an old answer. Only what is
///   asked after the pause says whether Tailscale works again.
actor TailscaleRequests {
  /// Tailscale answered, and has nothing under that address. It works.
  struct NoMatch: Error {}

  static let limit = 4
  static let longestPause = Duration.seconds(10)

  private struct Waiting {
    let query: TailscaleQuery
    var callers: [CheckedContinuation<TailscaleReply, any Error>]
  }

  private let ask: @Sendable (TailscaleQuery) async throws -> Data
  private let now: @Sendable () -> ContinuousClock.Instant
  /// Not sent yet, in the order they came, each query once.
  private var waiting: [Waiting] = []
  private var sent: Set<TailscaleQuery> = []
  /// Counts the failures. A request sent before the last one says nothing new,
  /// whether it fails with it or was answered just before.
  private var era = 0
  private var pause = Duration.seconds(1)
  private var pausedUntil: ContinuousClock.Instant?

  init(ask: @escaping @Sendable (TailscaleQuery) async throws -> Data,
       now: @escaping @Sendable () -> ContinuousClock.Instant = { .now }) {
    self.ask = ask
    self.now = now
  }

  func answer(_ query: TailscaleQuery) async throws -> TailscaleReply {
    if isPaused { throw Self.paused }
    return try await withCheckedThrowingContinuation { caller in
      if let index = waiting.firstIndex(where: { $0.query == query }) {
        waiting[index].callers.append(caller)
      } else {
        waiting.append(Waiting(query: query, callers: [caller]))
      }
      send()
    }
  }

  /// Tailscale disconnected, so a failure before says nothing about how it
  /// answers once it is back.
  func forgetFailures() {
    era += 1
    works()
  }

  private func works() {
    pause = .seconds(1)
    pausedUntil = nil
  }

  /// How many callers wait for a request that has not been sent.
  var waitingCallers: Int { waiting.reduce(0) { $0 + $1.callers.count } }

  private static let paused = TailscaleTailnet.Unavailable(description: "Tailscale did not answer.")

  private var isPaused: Bool { pausedUntil.map { now() < $0 } ?? false }

  private func send() {
    while sent.count < Self.limit, let index = waiting.firstIndex(where: { !sent.contains($0.query) }) {
      let next = waiting.remove(at: index)
      sent.insert(next.query)
      let era = era
      Task {
        let result: Result<TailscaleReply, any Error>
        do { result = .success(try TailscaleReply(try await ask(next.query))) } catch { result = .failure(error) }
        finish(next, sentIn: era, result)
      }
    }
  }

  private func finish(_ request: Waiting, sentIn era: Int, _ result: Result<TailscaleReply, any Error>) {
    sent.remove(request.query)
    switch result {
    case _ where era != self.era: break
    case .success: works()
    case .failure(is NoMatch): break
    case .failure:
      self.era += 1
      pausedUntil = now() + pause
      pause = min(pause * 2, Self.longestPause)
    }
    for caller in request.callers { caller.resume(with: result) }
    if isPaused {
      for caller in waiting.flatMap(\.callers) { caller.resume(throwing: Self.paused) }
      waiting = []
    }
    send()
  }
}
