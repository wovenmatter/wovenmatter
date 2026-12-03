import Foundation
import WovenLibrary
import WovenProtocol

/// Every machine's scheduler entries, read from this host's library, which
/// holds them all through sync. Entries this host runs carry their state; a
/// device runs none. Saving and deleting stay with the scheduler, on the
/// machine that runs the entry.
package func registerScheduleList(_ router: inout Router, library: Library) {
  router.on(ListSchedules.self) { _, _ in
    try await library.schedules()
  }
}
