import Foundation

/// The listening socket on this machine's tailnet address, kept in step with
/// Tailscale. Tailscale may connect after the server starts (a Mac's server
/// starts at login, before Tailscale has an address), disconnect and connect
/// again, or give the machine another address. So the tailnet is looked at
/// again and again: while Tailscale is connected a socket listens on the
/// address it gives, and while it is not, none does.
actor TailnetListener {
  typealias Open = @Sendable (_ host: String, _ port: Int) async throws -> Listener

  private let tailnet: any Tailnet
  private let port: Int
  private let interval: Duration
  private let log: @Sendable (String) -> Void
  private var open: Open?
  private var listener: (host: String, socket: Listener)?
  private var looking: Task<Void, Never>?
  /// The look under way or last finished; the next one waits for it, so two never overlap.
  private var look: Task<Void, Never>?
  private var said: String?
  /// Called each time it starts listening after the start.
  private var opened: (@Sendable () async -> Void)?
  private var watchers: [UUID: AsyncStream<Void>.Continuation] = [:]

  init(tailnet: any Tailnet, port: Int, interval: Duration,
       log: @escaping @Sendable (String) -> Void = { FileHandle.standardOutput.write(Data(("woven-server: " + $0 + "\n").utf8)) }) {
    self.tailnet = tailnet
    self.port = port
    self.interval = interval
    self.log = log
  }

  /// Where it listens now: nil while Tailscale is not connected.
  var address: (host: String, port: Int)? {
    listener.map { ($0.host, $0.socket.port ?? port) }
  }

  /// Looks at Tailscale once, so a server started while it is connected
  /// listens before this returns, then again at every interval. `opened` is
  /// called each time it starts listening after that: the machine is back on
  /// the tailnet.
  func start(open: @escaping Open, opened: (@Sendable () async -> Void)? = nil) async {
    guard looking == nil else { return }
    self.open = open
    await lookNow()
    self.opened = opened
    let interval = interval
    looking = Task { [weak self] in
      while !Task.isCancelled {
        try? await Task.sleep(for: interval)
        if Task.isCancelled { return }
        await self?.lookNow()
      }
    }
  }

  /// Stops looking and listening. Open connections are closed by their owners.
  func stop() async {
    looking?.cancel()
    looking = nil
    open = nil
    opened = nil
    await look?.value
    await close()
  }

  /// Looks at Tailscale now, instead of at the next interval.
  func lookNow() async {
    let previous = look
    let next = Task {
      await previous?.value
      await self.match()
    }
    look = next
    await next.value
  }

  /// Yields whenever it starts or stops listening, until the stream ends.
  func changes() -> AsyncStream<Void> {
    let (stream, continuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
    let id = UUID()
    watchers[id] = continuation
    continuation.onTermination = { [weak self] _ in Task { await self?.unwatch(id) } }
    return stream
  }

  private func unwatch(_ id: UUID) {
    watchers[id] = nil
  }

  /// Makes the socket match Tailscale: open on the address it gives now, and
  /// on no other. A socket that has ended by itself is opened again.
  private func match() async {
    guard open != nil else { return }
    let host = (try? await tailnet.thisMachine())?.host
    if let listener, listener.host == host, listener.socket.isOpen { return }
    await close()
    guard let host else {
      say("Tailscale is not connected; other machines cannot reach this one until it is")
      return
    }
    // Asked for again: a stop may have come while Tailscale answered.
    guard let open else { return }
    do {
      let socket = try await open(host, port)
      guard self.open != nil else {
        await socket.stop()
        return
      }
      listener = (host, socket)
      say("listening for other machines on \(host):\(socket.port ?? port)")
      for watcher in watchers.values { watcher.yield() }
      await opened?()
    } catch {
      say("could not listen for other machines on \(host):\(port): \(error)")
    }
  }

  private func close() async {
    guard let old = listener else { return }
    listener = nil
    // What comes next is said, even the same address again.
    said = nil
    await old.socket.stop()
    for watcher in watchers.values { watcher.yield() }
  }

  /// Logs a change once, not again at every look.
  private func say(_ line: String) {
    guard line != said else { return }
    said = line
    log(line)
  }
}
