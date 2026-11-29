import Foundation
import WovenProtocol

/// Limits for the bots on their host, from the synced setting
/// `bots.resources` (`{"poolBytes", "perBotBytes", "diskBytes"}`, each a
/// byte count or null for no cap).
public struct BotsResources: Codable, Sendable, Hashable {
  /// The memory every bot shares: the VM on a Mac, the engine's slice on Linux.
  public var poolBytes: Int64?
  /// Each bot's container memory limit.
  public var perBotBytes: Int64?
  /// One cap on what the bots store.
  public var diskBytes: Int64?

  public static let setting = "bots.resources"
  public static let defaults = BotsResources(poolBytes: 8 << 30, perBotBytes: 4 << 30, diskBytes: 50 << 30)

  public init(poolBytes: Int64?, perBotBytes: Int64?, diskBytes: Int64?) {
    self.poolBytes = poolBytes
    self.perBotBytes = perBotBytes
    self.diskBytes = diskBytes
  }
}

/// The Docker Engine the bots' containers run in, on the host: on a
/// Mac, Woven's own Linux VM through the VM helper; on Linux, the dedicated
/// dockerd. The runtime is given only its socket.
protocol BotsEngine: Sendable {
  /// "mac-vm" or "linux-dockerd", as the runtime's config names it.
  var kind: String { get }
  /// Starts the engine, or finds it running, and returns its Docker socket.
  /// Throws an error whose description says what the person can do.
  func prepare(_ resources: BotsResources) async throws -> String
  /// Applies changed limits to a running engine.
  func apply(_ resources: BotsResources) async throws
  /// This machine's memory and disk, and what the bots store.
  func capacity() async -> BotsCapacity?
  /// The bots moved away or the server stops: release what `prepare` started.
  func stop() async

  /// What installing or updating needs before or besides running the bots
  /// here: nil when nothing does, and for an engine that is never installed.
  func needs() async -> BotsEngineSetup.Action?
  /// Whether anything of this engine is on this machine for `remove` to take away.
  func isInstalled() async -> Bool
  /// Installs or updates the engine, with `resources` as its limits, or
  /// removes it with everything the bots stored in it. Removing an engine
  /// that is not there does nothing. Fails with `passwordNeeded` when sudo
  /// asks for a password and none was given, and `wrongPassword` when it
  /// refuses the one given.
  func perform(_ action: BotsEngineSetup.Action, password: String?, resources: BotsResources) async throws
  /// On a machine that is not the host: fails with why the bots could not
  /// run here although nothing needs installing (another account's engine,
  /// or one that does not answer).
  func checkReady() async throws
  /// A command `perform` started still runs past its reply (it took too long).
  func busy() async -> Bool
  /// Returns once nothing `perform` started still runs.
  func settled() async
}

/// An engine that is never installed and has nothing to remove.
extension BotsEngine {
  func needs() async -> BotsEngineSetup.Action? { nil }
  func isInstalled() async -> Bool { false }
  func checkReady() async throws {}
  func busy() async -> Bool { false }
  func settled() async {}
  func perform(_ action: BotsEngineSetup.Action, password: String?, resources: BotsResources) async throws {}
}

/// `WOVEN_BOTS_ENGINE_SOCKET` names a Docker socket to use as it is, for
/// development and tests: nothing is set up or stopped.
struct GivenBotsEngine: BotsEngine {
  let socket: String
  var kind: String { "linux-dockerd" }

  func prepare(_ resources: BotsResources) async throws -> String {
    guard FileManager.default.fileExists(atPath: socket) else {
      throw RuntimeError.failed("No Docker socket at \(socket).")
    }
    return socket
  }

  func apply(_ resources: BotsResources) async throws {}
  func capacity() async -> BotsCapacity? { nil }
  func stop() async {}
}

/// The engine for this machine: the given socket when one is set, else the
/// platform's own.
func standardBotsEngine(dataFolder: URL, instance: String?) -> any BotsEngine {
  if let socket = ProcessInfo.processInfo.environment["WOVEN_BOTS_ENGINE_SOCKET"], !socket.isEmpty {
    return GivenBotsEngine(socket: socket)
  }
  return platformBotsEngine(dataFolder: dataFolder, instance: instance)
}
