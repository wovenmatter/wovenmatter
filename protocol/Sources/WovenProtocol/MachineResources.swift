/// A live reading from the answering machine or connected Apple device.
/// Each measurement can be unavailable independently.
public struct ReadResources: Request {
  public static let method = "machines.resources"
  public typealias Reply = MachineResources
  public init() {}
}

public struct MachineResources: Codable, Sendable {
  public struct Memory: Codable, Sendable {
    public var usedBytes: Int64
    public var totalBytes: Int64
    public init(usedBytes: Int64, totalBytes: Int64) {
      self.usedBytes = usedBytes
      self.totalBytes = totalBytes
    }
  }

  public enum ThermalState: String, Codable, Sendable {
    case nominal, fair, serious, critical
  }

  /// Busy share of all CPUs together, from zero to one.
  public var cpu: Double?
  public var logicalProcessors: Int
  public var memory: Memory?
  public var storage: MachineStorage?
  public var temperatureCelsius: Double?
  public var thermalState: ThermalState?

  public init(cpu: Double?, logicalProcessors: Int, memory: Memory?, storage: MachineStorage?,
              temperatureCelsius: Double? = nil, thermalState: ThermalState? = nil) {
    self.cpu = cpu
    self.logicalProcessors = logicalProcessors
    self.memory = memory
    self.storage = storage
    self.temperatureCelsius = temperatureCelsius
    self.thermalState = thermalState
  }
}
