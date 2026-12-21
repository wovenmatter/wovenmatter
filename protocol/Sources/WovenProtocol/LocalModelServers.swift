import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

/// An OpenAI Responses-compatible model server. Only the server core
/// handles its key, sealed separately for each device on the tailnet.
public struct LocalModelServer: Codable, Sendable, Hashable {
  /// `local-server-<uuid>`, the provider Pi Durable's settings name it by.
  public var id: String
  public var url: String
  public var models: [String]
  /// When the server was last checked.
  public var verifiedAt: Date
  /// The context window in tokens of each model whose catalog entry reported
  /// one when the server was last checked. OpenAI's catalog has no such field,
  /// so many servers report none.
  public var reportedContextWindows: [String: Int]?
  /// The context windows the person set, by model. They come before what the
  /// server reports and stay when it is checked again.
  public var contextWindows: [String: Int]?
  /// Output ceilings are independent of context size. Keep discovery and overrides separate.
  public var reportedMaxOutputTokens: [String: Int]?
  public var maxOutputTokens: [String: Int]?
  /// The display name of each model whose catalog entry gave one when the
  /// server was last checked, such as Magnitude's `name`. OpenAI's catalog has
  /// none. Only for showing: requests always use the model's id.
  public var reportedNames: [String: String]?
  /// The reasoning each model's catalog entry reported when the server was
  /// last checked, by model. OpenAI's catalog has no such field, so a model
  /// without one is used without naming an effort.
  public var reportedReasoning: [String: LocalModelReasoning]?

  public static let maximumServers = 12

  /// Share only addresses that mean the same thing on another device.
  /// A loopback or LAN address there could send a key to another server.
  public var isShared: Bool { tailnetModelURL(url) != nil }

  public enum Limit: String, Codable, Sendable, CaseIterable {
    case contextWindow, maxOutputTokens
    public static let range = 1...2_147_483_647
  }

  public init(id: String, url: String, models: [String], verifiedAt: Date,
              reportedContextWindows: [String: Int]? = nil, contextWindows: [String: Int]? = nil,
              reportedMaxOutputTokens: [String: Int]? = nil, maxOutputTokens: [String: Int]? = nil,
              reportedNames: [String: String]? = nil, reportedReasoning: [String: LocalModelReasoning]? = nil) {
    self.id = id
    self.url = url
    self.models = models
    self.verifiedAt = verifiedAt
    self.reportedContextWindows = reportedContextWindows
    self.contextWindows = contextWindows
    self.reportedMaxOutputTokens = reportedMaxOutputTokens
    self.maxOutputTokens = maxOutputTokens
    self.reportedNames = reportedNames
    self.reportedReasoning = reportedReasoning
  }

  public struct TokenLimit: Sendable {
    public let reported: Int?
    public let override: Int?
    public var tokens: Int? { override ?? reported }
  }

  public func limit(_ kind: Limit, of model: String) -> TokenLimit {
    func valid(_ counts: [String: Int]?) -> Int? {
      guard let tokens = counts?[model], Limit.range.contains(tokens) else { return nil }
      return tokens
    }
    switch kind {
    case .contextWindow: return TokenLimit(reported: valid(reportedContextWindows), override: valid(contextWindows))
    case .maxOutputTokens: return TokenLimit(reported: valid(reportedMaxOutputTokens), override: valid(maxOutputTokens))
    }
  }

  /// The name to show for `model`: the one its catalog entry gave, else one read from its id.
  /// A reported name's trailing note, such as Magnitude's "(NVFP4)", is left out, unless
  /// another of this server's models would then show the same name.
  public func displayName(of model: String) -> String {
    guard let reported = reportedNames?[model] else { return Self.readableName(model) }
    let name = Self.withoutTrailingNote(reported)
    let shared = models.contains { $0 != model && reportedNames?[$0].map(Self.withoutTrailingNote) == name }
    return shared ? reported : name
  }

  /// `name` without a trailing parenthesized note: "Qwen4 35B-A3B (NVFP4)" → "Qwen4 35B-A3B".
  static func withoutTrailingNote(_ name: String) -> String {
    guard name.hasSuffix(")"), let open = name.lastIndex(of: "(") else { return name }
    let rest = name[..<open].trimmingCharacters(in: .whitespaces)
    return rest.isEmpty ? name : rest
  }

  /// A readable name from a model id alone: a Hugging Face id's repository
  /// (`hf:Qwen/Qwen3-32B-GGUF:Q4_K_M` → "Qwen3 32B Q4_K_M"), a path's file, or
  /// the id itself, without `hf:`, a model file's extension or a GGUF or MLX
  /// packaging word, and with dashes and colons as spaces.
  public static func readableName(_ id: String) -> String {
    var rest = Substring(id.trimmingCharacters(in: .whitespaces))
    for prefix in ["hf:", "huggingface:", "hf.co/", "huggingface.co/"] where rest.lowercased().hasPrefix(prefix) {
      rest = rest.dropFirst(prefix.count)
      break
    }
    let parts = rest.split(separator: "/")
    // owner/repository[/folder/file]: the repository names the model. A file path's last part does.
    var name = rest.hasPrefix("/") ? parts.last ?? rest : parts.count >= 2 ? parts[1] : parts.first ?? rest
    for suffix in [".gguf", ".safetensors", ".bin"] where name.lowercased().hasSuffix(suffix) {
      name = name.dropLast(suffix.count)
      break
    }
    let words = name.split(whereSeparator: { $0 == "-" || $0 == ":" || $0 == " " })
      .filter { !["gguf", "mlx"].contains($0.lowercased()) }
    return words.isEmpty ? id : words.joined(separator: " ")
  }
}

/// What a model server reported about one model's reasoning: the efforts it
/// takes, by the server's own names (`none` for none), the one it uses when a
/// request names none, whether it reasons unasked, and whether it always
/// reasons. Pi Durable offers a thinking level for each effort it knows.
public struct LocalModelReasoning: Codable, Sendable, Hashable {
  public var efforts: [String]
  public var defaultEffort: String?
  public var defaultEnabled: Bool?
  public var mandatory: Bool?

  public init(efforts: [String], defaultEffort: String? = nil, defaultEnabled: Bool? = nil, mandatory: Bool? = nil) {
    self.efforts = efforts
    self.defaultEffort = defaultEffort
    self.defaultEnabled = defaultEnabled
    self.mandatory = mandatory
  }
}

/// The model servers of the machine asked.
public struct ListLocalModelServers: Request {
  public static let method = "localModelServers.list"
  public typealias Reply = [LocalModelServer]
  public init() {}
}

/// Checks a model server from the machine asked and saves it there. With
/// `replacing`, that server is checked again with its URL; an empty key keeps
/// its saved one. Checking again takes the catalog's models, reported limits,
/// names and reasoning afresh and keeps the person's overrides.
public struct ConnectLocalModelServer: Request {
  public static let method = "localModelServers.connect"
  public typealias Reply = LocalModelServer
  public var url: String
  public var key: String
  public var replacing: String?

  public init(url: String, key: String, replacing: String? = nil) {
    self.url = url
    self.key = key
    self.replacing = replacing
  }
}

/// Sets one token limit of one model of a model server on the
/// machine asked. Without `tokens`, the model goes back to what its server reports.
public struct SetLocalModelLimit: Request {
  public static let method = "localModelServers.setLimit"
  public typealias Reply = LocalModelServer
  public var id: String
  public var model: String
  public var limit: LocalModelServer.Limit
  public var tokens: Int?

  public init(id: String, model: String, limit: LocalModelServer.Limit, tokens: Int?) {
    self.id = id
    self.model = model
    self.limit = limit
    self.tokens = tokens
  }
}

/// Removes a shared model server everywhere, or a private one here.
public struct RemoveLocalModelServer: Request {
  public static let method = "localModelServers.remove"
  public typealias Reply = Done
  public var id: String
  public init(id: String) { self.id = id }
}

/// The addresses accepted for shared model servers, including on iPhone and iPad.
public func tailnetModelURL(_ string: String) -> URL? {
  guard let url = URL(string: string), let host = url.host?.lowercased(), ["http", "https"].contains(url.scheme),
        url.user == nil, url.password == nil, url.query == nil, url.fragment == nil else { return nil }
  var v4 = in_addr(), v6 = in6_addr()
  let ipv4 = inet_pton(AF_INET, host, &v4) == 1 && ConnectionCode(address: host) != nil
  let bare = host.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
  let ipv6 = inet_pton(AF_INET6, bare, &v6) == 1 && bare.hasPrefix("fd7a:115c:a1e0:")
  let dns = host.hasSuffix(".") ? String(host.dropLast()) : host
  return ipv4 || ipv6 || (dns.hasSuffix(".ts.net") && dns.count > 7) ? url : nil
}
