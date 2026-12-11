import Foundation

/// An OpenAI Responses-compatible model server that Pi Durable on one machine
/// uses. It belongs to that machine and its key stays there; it never syncs.
public struct LocalModelServer: Codable, Sendable, Hashable {
  /// `local-server-<uuid>`, the provider Pi Durable's settings name it by.
  public var id: String
  public var url: String
  public var models: [String]
  /// When the machine last checked it.
  public var verifiedAt: Date
  /// The context window in tokens of each model whose catalog entry reported
  /// one when the server was last checked. OpenAI's catalog has no such field,
  /// so many servers report none.
  public var reportedContextWindows: [String: Int]?
  /// The context windows the person set, by model. They come before what the
  /// server reports and stay when it is checked again.
  public var contextWindows: [String: Int]?
  /// The display name of each model whose catalog entry gave one when the
  /// server was last checked, such as Magnitude's `name`. OpenAI's catalog has
  /// none. Only for showing: requests always use the model's id.
  public var reportedNames: [String: String]?
  /// The reasoning each model's catalog entry reported when the server was
  /// last checked, by model. OpenAI's catalog has no such field, so a model
  /// without one is used without naming an effort.
  public var reportedReasoning: [String: LocalModelReasoning]?

  /// The context windows a person can set: any positive count of tokens that fits 32 bits.
  public static let contextWindowRange = 1...2_147_483_647
  /// The context window Pi Durable plans for when neither the server nor the
  /// person gives one: as small as the windows local servers commonly start with.
  public static let unknownContextWindow = 16384

  public init(id: String, url: String, models: [String], verifiedAt: Date,
              reportedContextWindows: [String: Int]? = nil, contextWindows: [String: Int]? = nil,
              reportedNames: [String: String]? = nil, reportedReasoning: [String: LocalModelReasoning]? = nil) {
    self.id = id
    self.url = url
    self.models = models
    self.verifiedAt = verifiedAt
    self.reportedContextWindows = reportedContextWindows
    self.contextWindows = contextWindows
    self.reportedNames = reportedNames
    self.reportedReasoning = reportedReasoning
  }

  /// The context window Pi Durable uses for `model`: the one set, else the one
  /// reported, else none known.
  public func contextWindow(of model: String) -> Int? {
    contextWindows?[model] ?? reportedContextWindows?[model]
  }

  /// The context window Pi Durable is given for `model`: the known one, else `unknownContextWindow`.
  public func effectiveContextWindow(of model: String) -> Int {
    contextWindow(of: model) ?? Self.unknownContextWindow
  }

  /// Where `model`'s context window comes from.
  public enum ContextWindowSource: Sendable, Hashable {
    /// The person set it.
    case override
    /// The server's catalog reported it.
    case reported
    /// Neither: Pi Durable uses `unknownContextWindow`.
    case unknown
  }

  public func contextWindowSource(of model: String) -> ContextWindowSource {
    if contextWindows?[model] != nil { return .override }
    return reportedContextWindows?[model] != nil ? .reported : .unknown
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
/// its saved one. Checking again takes the catalog's models, reported context
/// windows, names and reasoning afresh and keeps the windows the person set.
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

/// Sets the context window, in tokens, of one model of a model server on the
/// machine asked. Without `tokens`, the model goes back to what its server reports.
public struct SetLocalModelContextWindow: Request {
  public static let method = "localModelServers.setContextWindow"
  public typealias Reply = LocalModelServer
  public var id: String
  public var model: String
  public var tokens: Int?

  public init(id: String, model: String, tokens: Int?) {
    self.id = id
    self.model = model
    self.tokens = tokens
  }
}

/// Removes a model server from the machine asked.
public struct RemoveLocalModelServer: Request {
  public static let method = "localModelServers.remove"
  public typealias Reply = Done
  public var id: String
  public init(id: String) { self.id = id }
}
