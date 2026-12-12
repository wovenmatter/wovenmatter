import Foundation

/// A machine's authoritative options for a new chat. Changes arrive even
/// when another machine already synced exactly the same lists.
public struct SubscribeRuntimeOptions: Subscription {
  public static let method = "runtimes.options"
  public typealias Reply = SessionConfiguration
  public typealias Event = SessionConfiguration
  public var runtime: RuntimeKind
  public init(runtime: RuntimeKind) { self.runtime = runtime }
}

public struct RuntimeDiscovery: Codable, Sendable, Hashable {
  public var runtime: RuntimeKind
  public var lastSuccess: Date?
  public var refreshing: Bool
  public var failure: String?
  public var installed: Bool?
  public var signedIn: Bool?
  public var modelCount: Int?
  public init(runtime: RuntimeKind, lastSuccess: Date?, refreshing: Bool, failure: String?) {
    self.runtime = runtime
    self.lastSuccess = lastSuccess
    self.refreshing = refreshing
    self.failure = failure
  }
}

public struct GetRuntimeDiscovery: Request {
  public static let method = "runtimes.discovery"
  public typealias Reply = [RuntimeDiscovery]
  public var refresh: Bool
  public init(refresh: Bool = false) { self.refresh = refresh }
}
