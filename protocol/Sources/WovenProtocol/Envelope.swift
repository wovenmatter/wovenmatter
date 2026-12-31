import Foundation

/// A request with a typed reply. Adding one to the protocol is one struct
/// conforming to this and one handler on the server.
public protocol Request: Codable, Sendable {
  associatedtype Reply: Codable, Sendable
  static var method: String { get }
}

/// A request whose reply opens a stream of events, delivered until the client
/// unsubscribes, the connection closes or the server ends it.
public protocol Subscription: Request {
  associatedtype Event: Codable, Sendable
}

/// The reply of a request that answers with nothing but success.
public struct Done: Codable, Sendable, Hashable {
  public init() {}
}

/// What each side says first. The server answers a client's hello with its own.
public struct Hello: Codable, Sendable, Hashable {
  public enum Role: String, Codable, Sendable {
    case ui
    case server
    /// An iPhone or iPad: the UI and the device's library, which syncs over
    /// the connections the device opens.
    case device
  }

  public var role: Role
  public var machine: Machine
  public var appVersion: String
  /// A server's library shape (its synced tables and columns, as one digest).
  /// Two servers with the same shape sync whatever their releases.
  public var libraryShape: String?

  public init(role: Role, machine: Machine, appVersion: String, libraryShape: String? = nil) {
    self.role = role
    self.machine = machine
    self.appVersion = appVersion
    self.libraryShape = libraryShape
  }
}

/// Every frame on a connection is one of these, as one JSON text message:
/// an object whose one member is its kind.
public enum Message: Sendable {
  /// The largest message either side accepts. Sync pages stay well below it.
  public static let maximumSize = 64 << 20

  case hello(Hello)
  case request(id: String, method: String, params: EncodedJSON)
  case reply(id: String, result: Result<EncodedJSON, ProtocolError>)
  case event(subscription: String, data: EncodedJSON)
  /// The server ended a subscription; `error` says why when it was not asked to.
  case end(subscription: String, error: ProtocolError?)

  private enum Kind: String {
    case hello, request, reply, event, end
  }

  private enum Field: String {
    case id, method, params, result, error, subscription, data
  }

  public func text() throws -> String {
    switch self {
    case .hello(let hello):
      String(decoding: try Wire.encoder.encode([Kind.hello.rawValue: hello]), as: UTF8.self)
    case .request(let id, let method, let params):
      try Self.text(.request, [(.id, EncodedJSON(encoding: id)), (.method, EncodedJSON(encoding: method)), (.params, params)])
    case .reply(let id, .success(let value)):
      try Self.text(.reply, [(.id, EncodedJSON(encoding: id)), (.result, value)])
    case .reply(let id, .failure(let error)):
      try Self.text(.reply, [(.error, EncodedJSON(encoding: error)), (.id, EncodedJSON(encoding: id))])
    case .event(let subscription, let data):
      try Self.text(.event, [(.data, data), (.subscription, EncodedJSON(encoding: subscription))])
    case .end(let subscription, let error):
      try Self.text(.end, (error.map { [(.error, try EncodedJSON(encoding: $0))] } ?? [])
        + [(.subscription, EncodedJSON(encoding: subscription))])
    }
  }

  /// One kind with its fields, each already JSON, given in the order of their names.
  private static func text(_ kind: Kind, _ fields: [(Field, EncodedJSON)]) -> String {
    var json = Data("{\"\(kind.rawValue)\":{".utf8)
    json.reserveCapacity(fields.reduce(64) { $0 + $1.1.bytes.count + 16 })
    for (index, (field, value)) in fields.enumerated() {
      json.append(contentsOf: "\(index == 0 ? "" : ",")\"\(field.rawValue)\":".utf8)
      json.append(value.bytes)
    }
    json.append(contentsOf: "}}".utf8)
    return String(decoding: json, as: UTF8.self)
  }

  public init(text: String) throws {
    var text = text
    self = try text.withUTF8 { try Message(bytes: $0) }
  }

  private init(bytes: UnsafeBufferPointer<UInt8>) throws {
    let kinds = try JSONMembers.read(bytes).compactMap { name, value in Kind(rawValue: name).map { ($0, value) } }
    guard let (kind, value) = kinds.first, kinds.count == 1 else {
      throw DecodingError.dataCorrupted(.init(codingPath: [], debugDescription: "A message has exactly one kind"))
    }
    if kind == .hello {
      self = .hello(try EncodedJSON(bytes: Data(value)).decode(Hello.self))
      return
    }
    let fields = try JSONMembers.read(value)
    /// A field that is there and not null.
    func field(_ field: Field) -> EncodedJSON? {
      guard let value = fields[field.rawValue], !value.elementsEqual("null".utf8) else { return nil }
      return EncodedJSON(bytes: Data(value))
    }
    func string(_ name: Field) throws -> String {
      guard let value = field(name) else {
        throw DecodingError.dataCorrupted(.init(codingPath: [], debugDescription: "This message has no \(name.rawValue)"))
      }
      return try value.decode(String.self)
    }
    switch kind {
    case .hello:
      fatalError("handled above")
    case .request:
      self = .request(id: try string(.id), method: try string(.method), params: field(.params) ?? EncodedJSON(bytes: Data("{}".utf8)))
    case .reply:
      if let error = field(.error) {
        self = .reply(id: try string(.id), result: .failure(Self.failure(error)))
      } else {
        self = .reply(id: try string(.id), result: .success(field(.result) ?? EncodedJSON(bytes: Data("null".utf8))))
      }
    case .event:
      guard fields[Field.data.rawValue] != nil else {
        throw DecodingError.dataCorrupted(.init(codingPath: [], debugDescription: "This event has no data"))
      }
      self = .event(subscription: try string(.subscription), data: field(.data) ?? EncodedJSON(bytes: Data("null".utf8)))
    case .end:
      self = .end(subscription: try string(.subscription), error: field(.error).map(Self.failure))
    }
  }

  /// The error a message carries. One that cannot be read is still an error:
  /// whoever waits on the reply, or for the events' end, is told.
  private static func failure(_ error: EncodedJSON) -> ProtocolError {
    (try? error.decode(ProtocolError.self)) ?? ProtocolError(.failed, "The other end reported an error that could not be read.")
  }
}

/// Why a request failed. `code` is for code to act on; `message` is for people.
public struct ProtocolError: Error, Codable, Sendable, Hashable {
  public struct Code: RawRepresentable, Codable, Sendable, Hashable {
    public var rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }

    public init(from decoder: any Decoder) throws {
      rawValue = try decoder.singleValueContainer().decode(String.self)
    }

    public func encode(to encoder: any Encoder) throws {
      var container = encoder.singleValueContainer()
      try container.encode(rawValue)
    }

    /// The request could not be read.
    public static let badRequest = Code(rawValue: "badRequest")
    /// No such method on this server.
    public static let unknownMethod = Code(rawValue: "unknownMethod")
    /// The thing named does not exist (or was deleted).
    public static let notFound = Code(rawValue: "notFound")
    /// It runs on another machine; ask that machine's server. `machineID` names it.
    public static let notOwner = Code(rawValue: "notOwner")
    /// The owning machine could not be reached.
    public static let ownerUnreachable = Code(rawValue: "ownerUnreachable")
    /// The two machines' libraries have different tables or columns, so they
    /// do not sync until both run the same release. `machineID` names the other one.
    public static let librariesDiffer = Code(rawValue: "librariesDiffer")
    /// The caller is not a machine of this tailnet.
    public static let refused = Code(rawValue: "refused")
    /// The runtime no longer has the native session behind this chat.
    public static let nativeSessionGone = Code(rawValue: "nativeSessionGone")
    /// A turn is already running.
    public static let busy = Code(rawValue: "busy")
    /// The subscriber fell too far behind and its subscription ended; subscribe again.
    public static let tooSlow = Code(rawValue: "tooSlow")
    /// The folder a chat moves to has no copy of the chat's repository; send
    /// it again with `clone` to clone the repository there first.
    public static let cloneNeeded = Code(rawValue: "cloneNeeded")
    /// A chat moving to another project has a turn running; send it again
    /// with `keepGoing` to say whether its agent goes on there.
    public static let keepGoingNeeded = Code(rawValue: "keepGoingNeeded")
    /// An idle chat leaves its checkout on this computer. Confirm with historyOnly set to true.
    public static let historyOnlyNeeded = Code(rawValue: "historyOnlyNeeded")
    /// Anything else that went wrong on the server.
    public static let failed = Code(rawValue: "failed")
  }

  public var code: Code
  public var message: String
  /// The machine the error points at, for `notOwner` and `librariesDiffer`.
  public var machineID: String?

  public init(_ code: Code, _ message: String, machineID: String? = nil) {
    self.code = code
    self.message = message
    self.machineID = machineID
  }
}

extension ProtocolError: LocalizedError {
  public var errorDescription: String? { message }
}
