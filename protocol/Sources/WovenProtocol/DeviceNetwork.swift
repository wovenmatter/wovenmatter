#if canImport(Network)
import Foundation

/// The servers a device may reach, one kind for as long as the app runs: what
/// it saved, what a server tells it of and what a person enters all have to be
/// there, so a development instance and the person's machines never mix.
public enum DeviceNetwork: Sendable {
  /// The person's machines, at their Tailscale addresses.
  case tailnet
  /// Development instances on this Mac's own loopback, without Tailscale.
  case loopback

  /// The loopback only for a debug build in the Simulator launched with
  /// `WOVENMATTER_CONNECT_LOOPBACK`, whatever that says: a mistyped port
  /// reaches nothing rather than the tailnet.
  public static let current: DeviceNetwork = loopbackSetting == nil ? .tailnet : .loopback

  /// The development instance to connect to at launch.
  public static var loopbackPort: Int? { loopbackSetting.flatMap(UInt16.init).flatMap { $0 > 0 ? Int($0) : nil } }

  private static var loopbackSetting: String? {
    #if DEBUG && targetEnvironment(simulator)
    ProcessInfo.processInfo.environment["WOVENMATTER_CONNECT_LOOPBACK"]
    #else
    nil
    #endif
  }

  public static let loopbackHost = "127.0.0.1"

  /// Whether a server at that address is on this network.
  public func admits(host: String, port: Int) -> Bool {
    switch self {
    case .tailnet: ConnectionCode(address: host, port: port)?.address == host
    case .loopback: host == Self.loopbackHost && (1...65535).contains(port)
    }
  }
}
#endif
