import Foundation
import Synchronization
import WovenLibrary
import WovenProtocol

/// The sessions `start_session` started on this machine lately, by who asked
/// and what they asked for. A caller whose reply was lost asks again with the
/// same title and message, and gets the session it started rather than another.
/// A start that failed is forgotten, so asking again tries again.
package actor SessionStarts {
  package struct Key: Hashable, Sendable {
    package let caller: String
    package let runtime: String
    package let folderID: String?
    package let title: String
    package let message: String
    package let independent: Bool
    package let wake: Bool
  }

  /// How long a start is recognised when asked for again.
  package static let remembered: Duration = .seconds(600)

  private var recent: [Key: (at: ContinuousClock.Instant, start: SessionStart)] = [:]

  /// The start already made for `key` lately, else a new one that `begin` carries out.
  package func start(_ key: Key, begin: @escaping @Sendable (SessionStart) async throws -> (session: Session, shown: SessionConfiguration?))
    -> (start: SessionStart, again: Bool) {
    let now = ContinuousClock.now
    recent = recent.filter { now - $0.value.at < Self.remembered }
    if let known = recent[key] { return (known.start, true) }
    let start = SessionStart()
    recent[key] = (now, start)
    start.work = Task {
      do {
        return try await begin(start)
      } catch {
        self.forget(key, start)
        throw error
      }
    }
    return (start, false)
  }

  /// Forgets a start, as when its session has gone.
  package func forget(_ key: Key, _ start: SessionStart) {
    if recent[key]?.start === start { recent[key] = nil }
  }
}

/// One start as it goes: its session once it exists, then how it ended.
package final class SessionStart: Sendable {
  private let made = Mutex<Session?>(nil)
  private let task = Mutex<Task<(session: Session, shown: SessionConfiguration?), any Error>?>(nil)

  package var session: Session? { made.withLock { $0 } }
  package func created(_ session: Session) { made.withLock { $0 = session } }

  fileprivate(set) var work: Task<(session: Session, shown: SessionConfiguration?), any Error>? {
    get { task.withLock { $0 } }
    set { task.withLock { $0 = newValue } }
  }
}

/// The result of `work` if it ends within `limit`, else nil while it goes on.
/// Waiting less never cancels it.
package func result<T: Sendable>(of work: Task<T, any Error>, within limit: Duration) async -> Result<T, any Error>? {
  let (results, deliver) = AsyncStream<Result<T, any Error>?>.makeStream()
  let waiter = Task { deliver.yield(await work.result) }
  let timer = Task {
    try? await Task.sleep(for: limit)
    deliver.yield(nil)
  }
  defer {
    waiter.cancel()
    timer.cancel()
  }
  for await value in results { return value }
  return nil
}
