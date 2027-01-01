import Foundation
import Synchronization
import WovenProtocol

/// The newest release of a runtime, and the installation it was looked up for.
package struct NewestRelease: Sendable {
  package var version: String
  package var installation: RuntimeInstallation.Identity?

  package init(version: String, installation: RuntimeInstallation.Identity? = nil) {
    self.version = version
    self.installation = installation
  }
}

/// The runtimes on this host, as their adapters report them, and the options
/// each last reported. A machine registers the list again with its harness
/// catalog's names and the latest releases; that one replaces this.
package func registerRuntimeList(_ router: inout Router, sessions: SessionManager,
                                 name: @escaping @Sendable (RuntimeKind) -> String = { $0.rawValue },
                                 latestRelease: (@Sendable (RuntimeKind) async -> NewestRelease?)? = nil,
                                 statusLimit: Double = 20) {
  let lastStatuses = Mutex<[RuntimeKind: RuntimeStatus]>([:])

  router.on(ListRuntimes.self) { request, _ in
    let runtimes = await sessions.allRuntimes
    return await withTaskGroup(of: RuntimeStatus.self) { group in
      for runtime in runtimes {
        group.addTask {
          // One slow CLI must not hold up the list: it is reported as it last
          // answered, or as not answering when it never has.
          var late = lastStatuses.withLock { $0[runtime.kind] }
            ?? RuntimeStatus(runtime: runtime.kind, name: name(runtime.kind),
                             installed: false, detail: "It did not answer in time.")
          late.statusTimedOut = true
          // The registry is asked beside the CLI, under its own limit: a slow or failed
          // registry leaves the status without update information, never without the CLI.
          async let latest = request.checkForUpdates
            ? firstOf(seconds: statusLimit, or: NewestRelease?.none) { await latestRelease?(runtime.kind) ?? nil } : nil
          var status = await firstOf(seconds: statusLimit, or: late) {
            let status = await runtime.status()
            // A cancelled CLI can return a failed sign-in and no version.
            // Neither is evidence of a change to the installed harness.
            guard !Task.isCancelled else { return status }
            lastStatuses.withLock { $0[runtime.kind] = status }
            await sessions.observed(status)
            return status
          }
          if request.checkForUpdates {
            // The CLI can change between the two: a release of another one says nothing of this one.
            let latest = await latest
            status.latestVersion = latest?.installation == status.installation?.identity ? latest?.version : nil
          }
          status.followsIntent = true
          return status
        }
      }
      var statuses: [RuntimeStatus] = []
      for await status in group { statuses.append(status) }
      return statuses.sorted { $0.name < $1.name }
    }
  }
  router.on(GetRuntimeConfiguration.self) { request, _ in
    await sessions.offers(request.runtime)
  }
  router.on(InstallRuntime.self) { request, _ in
    guard let runtime = await sessions.runtime(request.runtime) else {
      throw ProtocolError(.badRequest, "This machine has no \(request.runtime.rawValue) runtime.")
    }
    var status = try await sessions.install(runtime, intent: request.intent, installation: request.installation)
    status.followsIntent = true
    return status
  }
}

/// The value `body` returns, or `fallback` when it takes longer than `seconds`.
/// `body` is cancelled then, and not waited for.
package func firstOf<T: Sendable>(seconds: Double, or fallback: T, _ body: @escaping @Sendable () async -> T) async -> T {
  let (results, deliver) = AsyncStream<T>.makeStream()
  let work = Task { deliver.yield(await body()) }
  let timer = Task {
    try await Task.sleep(for: .seconds(seconds))
    deliver.yield(fallback)
  }
  var result = fallback
  for await value in results {
    result = value
    break
  }
  work.cancel()
  timer.cancel()
  return result
}
