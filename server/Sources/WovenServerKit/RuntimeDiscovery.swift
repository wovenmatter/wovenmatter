import Foundation
import Synchronization
import WovenProtocol

/// A slow view needs only the newest machine snapshot.
final class RuntimeOptionChanges: Sendable {
  private typealias Watch = (RuntimeKind, AsyncStream<Void>.Continuation)
  private let watchers = Mutex<[UUID: Watch]>([:])

  func send(_ kind: RuntimeKind) {
    let targets = watchers.withLock { $0.values.filter { $0.0 == kind } }
    for (_, target) in targets { target.yield(()) }
  }

  func subscribe(_ kind: RuntimeKind) -> AsyncStream<Void> {
    let id = UUID()
    let (stream, continuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
    watchers.withLock { $0[id] = (kind, continuation) }
    continuation.onTermination = { [weak self] _ in _ = self?.watchers.withLock { $0.removeValue(forKey: id) } }
    return stream
  }
}

func registerRuntimeDiscovery(_ router: inout Router, sessions: SessionManager) {
  router.subscription(SubscribeRuntimeOptions.self) { request, _ in
    let changes = sessions.optionChanges.subscribe(request.runtime)
    var empty = SessionConfiguration()
    empty.modelThinkingLevels = [:]
    let first = await sessions.offers(request.runtime) ?? empty
    let (stream, continuation) = AsyncStream<SessionConfiguration>.makeStream(bufferingPolicy: .bufferingNewest(1))
    let task = Task {
      defer { continuation.finish() }
      for await _ in changes {
        continuation.yield(sessions.configurations.configuration(request.runtime) ?? empty)
      }
    }
    continuation.onTermination = { _ in task.cancel() }
    return (first, stream.throwing)
  }
  router.on(GetRuntimeDiscovery.self) { request, _ in
    var list: [RuntimeDiscovery] = []
    for runtime in await sessions.allRuntimes {
      if request.refresh { await sessions.readAgain(runtime.kind) }
      let state = await sessions.discovery(runtime.kind)
      list.append(RuntimeDiscovery(runtime: runtime.kind, lastSuccess: state.lastSuccess,
                                   refreshing: state.refreshing, failure: state.failure))
    }
    return list.sorted { $0.runtime.rawValue < $1.runtime.rawValue }
  }
}
