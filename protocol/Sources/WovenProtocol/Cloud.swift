import Foundation

// Woven Matter Cloud: a Linux workspace Woven Matter hosts for the person, on
// boat.dev. It is a remote workspace like any other, except that it is not on
// the person's tailnet: machines reach it over its link (see
// docs/ARCHITECTURE.md, Cloud workspaces). Only a Mac's server creates one.

/// A size of cloud workspace, and what it costs the person. The one list of
/// plans: the app shows it and the server provisions from it.
public struct CloudPlan: Codable, Sendable, Hashable, Identifiable {
  public var id: String
  public var name: String
  /// What the person pays each month, in US dollars.
  public var monthlyPriceUSD: Int
  public var vcpus: Int
  public var memoryGB: Int
  public var diskGB: Int
  /// About how many bots can be working at the same moment. Any number of
  /// bots can be set up; more than this wait their turn for memory.
  public var botsAtOnce: Int
  /// boat's name for the machine size.
  public var boatType: String

  public init(id: String, name: String, monthlyPriceUSD: Int, vcpus: Int, memoryGB: Int, diskGB: Int,
              botsAtOnce: Int, boatType: String) {
    self.id = id
    self.name = name
    self.monthlyPriceUSD = monthlyPriceUSD
    self.vcpus = vcpus
    self.memoryGB = memoryGB
    self.diskGB = diskGB
    self.botsAtOnce = botsAtOnce
    self.boatType = boatType
  }

  public static let all: [CloudPlan] = [
    CloudPlan(id: "starter", name: "Starter", monthlyPriceUSD: 20, vcpus: 2, memoryGB: 4, diskGB: 51, botsAtOnce: 2,
              boatType: "small"),
    CloudPlan(id: "standard", name: "Standard", monthlyPriceUSD: 35, vcpus: 4, memoryGB: 8, diskGB: 51, botsAtOnce: 5,
              boatType: "default"),
    CloudPlan(id: "pro", name: "Pro", monthlyPriceUSD: 65, vcpus: 8, memoryGB: 16, diskGB: 111, botsAtOnce: 10,
              boatType: "large"),
  ]

  public static func named(_ id: String) -> CloudPlan? { all.first { $0.id == id } }
}

/// Creates a cloud workspace: a new boat machine of the plan's size, the
/// Linux server installed on it, and its link, then waits for this Mac to
/// link to it. Events as for `InstallServer`, starting at `provisioning`.
/// `boatAPIKey`, when given, is kept on this Mac for managing the workspace
/// later; until Woven Matter hosts cloud workspaces itself, the person's own
/// boat account pays for the machine.
public struct CreateCloudWorkspace: Subscription {
  public static let method = "cloud.create"
  public typealias Reply = Done
  public typealias Event = InstallEvent
  public var plan: String
  public var name: String?
  public var boatAPIKey: String?
  public init(plan: String, name: String? = nil, boatAPIKey: String? = nil) {
    self.plan = plan
    self.name = name
    self.boatAPIKey = boatAPIKey
  }
}

/// What this Mac's server can do about cloud workspaces now.
public struct CloudAccount: Request {
  public static let method = "cloud.account"
  public typealias Reply = CloudAccountStatus
  public init() {}
}

public struct CloudAccountStatus: Codable, Sendable, Hashable {
  /// This Mac holds a boat API key, so it can create and manage cloud workspaces.
  public var hasBoatAPIKey: Bool
  public init(hasBoatAPIKey: Bool) { self.hasBoatAPIKey = hasBoatAPIKey }
}

/// Keeps a boat API key on this Mac, or removes it when nil.
public struct SetBoatAPIKey: Request {
  public static let method = "cloud.setBoatAPIKey"
  public typealias Reply = Done
  public var key: String?
  public init(key: String?) { self.key = key }
}

/// What a UI on this Mac sends to connect to a cloud workspace's server
/// directly: its address and the link headers for one connection. Asked of
/// this Mac's own server over its local socket only; the UI never holds the
/// link key.
public struct CloudLinkTicket: Request {
  public static let method = "cloud.ticket"
  public typealias Reply = CloudLinkPass
  public var machineID: String
  public init(machineID: String) { self.machineID = machineID }
}

public struct CloudLinkPass: Codable, Sendable, Hashable {
  /// `wss://…`, boat's public address for the workspace's link port.
  public var url: String
  /// Headers for the WebSocket handshake. Good for one connection, briefly.
  public var headers: [String: String]
  /// The header the workspace answers with, and the value it must have, so
  /// the UI knows it reached the workspace and not something posing as it.
  public var replyHeader: String
  public var replyValue: String
  public init(url: String, headers: [String: String], replyHeader: String, replyValue: String) {
    self.url = url
    self.headers = headers
    self.replyHeader = replyHeader
    self.replyValue = replyValue
  }
}
