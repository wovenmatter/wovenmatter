import Synchronization
import Testing
import WovenProtocol
@testable import WovenServerKit

@Test
func windowAndBackgroundUpdateRequestOneRestart() async throws {
  let actions = Mutex<[ServerAction]>([])
  let control = LocalServerControl(removed: { false }) { action in
    actions.withLock { $0.append(action) }
    return true
  }
  let first = try await control.request(.restart)
  let second = try await control.request(.restart)
  await first.value
  await second.value
  #expect(actions.withLock { $0 } == [.restart])
}

@Test
func anUpdateCannotUndoStopOrRemoval() async throws {
  let removed = Mutex(false)
  let actions = Mutex<[ServerAction]>([])
  let stop = LocalServerControl(removed: { false }) { action in
    actions.withLock { $0.append(action) }
    return true
  }
  let removal = LocalServerControl(removed: { removed.withLock { $0 } }) { action in
    actions.withLock { $0.append(action) }
    return true
  }
  let stopping = try await stop.request(.stop)
  await #expect(throws: ProtocolError.self) { try await stop.request(.restart) }
  let restarting = try await removal.request(.restart)
  removed.withLock { $0 = true }
  await restarting.value
  await stopping.value
  #expect(actions.withLock { $0 } == [.stop])
}

@Test
func shutdownCancelsAPendingUpdateRestart() async throws {
  let control = LocalServerControl(removed: { false }) { _ in
    Issue.record("A closing server must not schedule a restart")
    return true
  }
  let restarting = try await control.request(.restart)
  await control.close()
  await restarting.value
  await #expect(throws: ProtocolError.self) { try await control.request(.restart) }
}

@Test
func failedRestartCanBeRetried() async throws {
  let calls = Mutex(0)
  let control = LocalServerControl(removed: { false }) { _ in
    calls.withLock { $0 += 1 }
    return false
  }
  try await control.request(.restart).value
  try await control.request(.restart).value
  #expect(calls.withLock { $0 } == 2)
}
