import Foundation

// Starting, stopping and restarting a machine's server, reading its log, and
// this Mac's idle-sleep policy. A running server carries these out for itself;
// a Mac's server carries them out over SSH for a Linux machine whose server it
// cannot reach.

public enum ServerAction: String, Codable, Sendable, Hashable {
  case start, stop, restart
}

/// Starts, stops or restarts `machineID`'s server. Stopping or restarting a
/// server that has a turn running replies `confirmationRequired` and does
/// nothing unless `confirmed`. The reply comes before the server goes down.
public struct ControlServer: Request {
  public static let method = "server.control"
  public typealias Reply = ServerControlResult
  public var machineID: String
  public var action: ServerAction
  public var confirmed: Bool
  public init(machineID: String, action: ServerAction, confirmed: Bool = false) {
    self.machineID = machineID
    self.action = action
    self.confirmed = confirmed
  }
}

public struct ServerControlResult: Codable, Sendable, Hashable {
  public var confirmationRequired: Bool
  public init(confirmationRequired: Bool) { self.confirmationRequired = confirmationRequired }
}

/// The end of `machineID`'s server log.
public struct ServerLog: Request {
  public static let method = "server.log"
  public typealias Reply = String
  public var machineID: String
  public init(machineID: String) { self.machineID = machineID }
}

/// On which power sources a Mac's server keeps it from idle sleep while a
/// turn runs there: never, only when plugged in, or always. A per-machine
/// setting under `settingKey(machineID:)`; unset means always.
public struct IdleSleepPolicy: Codable, Sendable, Hashable {
  public var externalPower: Bool
  public var batteryPower: Bool
  public init(externalPower: Bool = true, batteryPower: Bool = true) {
    self.externalPower = externalPower
    self.batteryPower = batteryPower
  }

  /// Whether the Mac stays awake on this power source. Staying awake on
  /// battery means staying awake when plugged in too, so a policy saved as
  /// battery only reads as always.
  public func keepsAwake(onBattery: Bool) -> Bool {
    onBattery ? batteryPower : externalPower || batteryPower
  }

  public static func settingKey(machineID: String) -> String { "power.idleSleep.\(machineID)" }
}

/// Check for work an app update would interrupt. Only the local updater can ask to stop.
public struct PrepareAppUpdate: Request {
  public static let method = "server.prepareAppUpdate"
  public typealias Reply = Done
  public var stop: Bool
  public var confirmed: Bool
  /// The installing Mac has staged the files and is about to restart systemd.
  public var staged: Bool
  public init(stop: Bool = false, confirmed: Bool = false, staged: Bool = false) {
    self.staged = staged
    self.stop = stop
    self.confirmed = confirmed
  }
}
