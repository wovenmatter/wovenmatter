import Foundation

// The MCP gateway: MCP servers the person sets up once, in Woven Matter, for
// every agent it runs. Agents never connect to them directly. Each session is
// given each server as a stdio server, the same bridge as the Woven MCP, and
// the server of the machine it runs on relays it: it starts a command server
// itself, or reaches a URL server with the sign-in Woven Matter holds for it.
// Keys and sign-ins stay in the library, sealed, and never reach an agent.

/// An HTTP header or an environment variable a gateway server is reached or
/// started with. A secret's value never comes back from a server.
public struct GatewayValue: Codable, Sendable, Hashable {
  public var name: String
  /// The value, when it is not secret; empty for a secret.
  public var value: String
  public var isSecret: Bool
  /// A secret whose value is saved.
  public var isSaved: Bool

  public init(name: String, value: String = "", isSecret: Bool = false, isSaved: Bool = false) {
    self.name = name
    self.value = value
    self.isSecret = isSecret
    self.isSaved = isSaved
  }
}

/// How a gateway server is reached.
public enum GatewayTransport: Codable, Sendable, Hashable {
  /// Streamable HTTP at `url`.
  case http(url: String, headers: [GatewayValue])
  /// A command the server starts in the session's folder.
  case command(command: String, arguments: [String], environment: [GatewayValue])

  public var values: [GatewayValue] {
    switch self {
    case .http(_, let headers): headers
    case .command(_, _, let environment): environment
    }
  }
}

/// One server in the gateway. Its name is what agents call it, so it is
/// unique: a lowercase letter, then lowercase letters, digits, `-` and `_`,
/// at most 48 characters, and never `woven`.
public struct GatewayServer: Codable, Sendable, Hashable, Identifiable {
  public var id: String { name }
  public var name: String
  public var transport: GatewayTransport
  public var isEnabled: Bool
  /// A client registered with the server's sign-in, for a server that takes
  /// only clients registered with it (Google's).
  public var clientID: String?
  /// Whether that client's secret is saved.
  public var hasClientSecret: Bool
  /// The sign-in server trusted with that secret, when it is not on the
  /// server's own origin (Google's is accounts.google.com).
  public var issuer: String?

  public init(name: String, transport: GatewayTransport, isEnabled: Bool = true, clientID: String? = nil,
              hasClientSecret: Bool = false, issuer: String? = nil) {
    self.name = name
    self.transport = transport
    self.isEnabled = isEnabled
    self.clientID = clientID
    self.hasClientSecret = hasClientSecret
    self.issuer = issuer
  }

  /// Whether `name` can name a gateway server.
  public static func isValidName(_ name: String) -> Bool {
    guard name != "woven", (1...48).contains(name.count), let first = name.unicodeScalars.first,
          ("a"..."z").contains(first) else { return false }
    return name.unicodeScalars.allSatisfy { ("a"..."z").contains($0) || ("0"..."9").contains($0) || $0 == "-" || $0 == "_" }
  }
}

/// Where Woven Matter's sign-in to a URL server stands.
public enum GatewaySignIn: String, Codable, Sendable, Hashable {
  case signedIn
  /// It offers a sign-in Woven Matter does not hold.
  case signedOut
  /// It answers but offers no sign-in; its headers are all it takes.
  case noSignIn
  /// It offers no sign-in and refuses its headers: a key is missing or wrong.
  case refused
  /// Nothing answered.
  case unreachable
}

public struct GatewayServerState: Codable, Sendable, Hashable, Identifiable {
  public var id: String { server.name }
  public var server: GatewayServer
  /// For a URL server; nil for a command.
  public var signIn: GatewaySignIn?

  public init(server: GatewayServer, signIn: GatewaySignIn?) {
    self.server = server
    self.signIn = signIn
  }
}

/// A server an agent on this machine loads from its own config file, which
/// can be added to the gateway. Values the file writes out come blank and
/// secret, to be entered again; `${NAME}` references come as written.
public struct FoundGatewayServer: Codable, Sendable, Hashable, Identifiable {
  public var id: String { [server.name, agents.joined(separator: ","), project ?? "", "\(server.transport)"].joined(separator: "\n") }
  public var server: GatewayServer
  /// The values to enter again.
  public var valuesToEnter: [String]
  /// The agents whose config names it, such as Claude Code and Codex.
  public var agents: [String]
  /// The one project folder it is set for, when it is not for every project.
  public var project: String?

  public init(server: GatewayServer, valuesToEnter: [String], agents: [String], project: String? = nil) {
    self.server = server
    self.valuesToEnter = valuesToEnter
    self.agents = agents
    self.project = project
  }
}

/// The gateway as the UI shows it.
public struct MCPGatewaySettings: Codable, Sendable, Hashable {
  /// Whether sessions get the gateway's servers.
  public var isEnabled: Bool
  public var servers: [GatewayServerState]
  /// Servers this machine's agents load that the gateway does not have.
  public var found: [FoundGatewayServer]

  public init(isEnabled: Bool, servers: [GatewayServerState], found: [FoundGatewayServer]) {
    self.isEnabled = isEnabled
    self.servers = servers
    self.found = found
  }
}

/// Reads the gateway. Only the UI on this machine asks.
public struct GetMCPGateway: Request {
  public static let method = "mcp.gateway"
  public typealias Reply = MCPGatewaySettings
  public init() {}
}

/// Turns the gateway on or off for every machine's sessions.
public struct SetMCPGatewayEnabled: Request {
  public static let method = "mcp.gateway.enable"
  public typealias Reply = MCPGatewaySettings
  public var isEnabled: Bool
  public init(isEnabled: Bool) { self.isEnabled = isEnabled }
}

/// Adds a server, or replaces the one named `replacing`. A secret value is
/// set from `secrets` by its name, or keeps the value saved for it; the same
/// for `clientSecret`, which an empty text removes.
public struct SaveGatewayServer: Request {
  public static let method = "mcp.gateway.save"
  public typealias Reply = MCPGatewaySettings
  public var server: GatewayServer
  public var replacing: String?
  public var secrets: [String: String]
  public var clientSecret: String?

  public init(server: GatewayServer, replacing: String? = nil, secrets: [String: String] = [:], clientSecret: String? = nil) {
    self.server = server
    self.replacing = replacing
    self.secrets = secrets
    self.clientSecret = clientSecret
  }
}

/// Removes a server, its saved values and its sign-in.
public struct RemoveGatewayServer: Request {
  public static let method = "mcp.gateway.remove"
  public typealias Reply = MCPGatewaySettings
  public var name: String
  public init(name: String) { self.name = name }
}

/// Starts signing in to a URL server: the reply is the page to approve on,
/// which returns to a listener on this machine. Only the UI on this machine asks.
public struct StartGatewaySignIn: Request {
  public static let method = "mcp.gateway.signIn"
  public typealias Reply = GatewaySignInPage
  public var name: String
  public init(name: String) { self.name = name }
}

public struct GatewaySignInPage: Codable, Sendable, Hashable {
  public var authorizationURL: String
  public init(authorizationURL: String) { self.authorizationURL = authorizationURL }
}

/// Waits for the sign-in started for `name` to finish, for at most ten
/// minutes, and replies once it is saved. It fails with the reason.
public struct FinishGatewaySignIn: Request {
  public static let method = "mcp.gateway.signIn.finish"
  public typealias Reply = MCPGatewaySettings
  public var name: String
  public init(name: String) { self.name = name }
}

/// Stops the sign-in started for `name`: the browser coming back later saves nothing.
public struct CancelGatewaySignIn: Request {
  public static let method = "mcp.gateway.signIn.cancel"
  public typealias Reply = MCPGatewaySettings
  public var name: String
  public init(name: String) { self.name = name }
}

/// Forgets Woven Matter's sign-in to a server on every machine.
public struct SignOutGatewayServer: Request {
  public static let method = "mcp.gateway.signOut"
  public typealias Reply = MCPGatewaySettings
  public var name: String
  public init(name: String) { self.name = name }
}
