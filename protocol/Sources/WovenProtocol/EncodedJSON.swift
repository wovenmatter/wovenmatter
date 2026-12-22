import Foundation

/// A value as the JSON it travels as. Request parameters, replies and events
/// are encoded once by whoever makes them, carried in the envelope as they
/// are, and decoded once by whoever knows the method.
public struct EncodedJSON: Sendable, Hashable {
  let bytes: Data

  init(bytes: Data) { self.bytes = bytes }

  public init(encoding value: some Encodable) throws {
    bytes = try Wire.encoder.encode(value)
  }

  /// This value decoded as `type`.
  public func decode<T: Decodable>(_ type: T.Type) throws -> T {
    try Wire.decoder.decode(type, from: bytes)
  }
}

/// Finds the members of a JSON object without decoding their values, so an
/// envelope is read without reading what it carries. A value is checked only
/// for where it ends; decoding it checks the rest.
struct JSONMembers {
  private let bytes: UnsafeBufferPointer<UInt8>
  private var index: Int

  /// The members of the object that is all of `bytes`, by name.
  static func read(_ bytes: UnsafeBufferPointer<UInt8>) throws -> [String: UnsafeBufferPointer<UInt8>] {
    var reader = JSONMembers(bytes: bytes, index: 0)
    let members = try reader.object()
    reader.skipSpace()
    guard reader.index == bytes.count else { throw malformed }
    return members
  }

  private static let malformed = DecodingError.dataCorrupted(.init(codingPath: [], debugDescription: "A message is one JSON object"))

  private mutating func object() throws -> [String: UnsafeBufferPointer<UInt8>] {
    var members: [String: UnsafeBufferPointer<UInt8>] = [:]
    try take(UInt8(ascii: "{"))
    if next() == UInt8(ascii: "}") { index += 1; return members }
    while true {
      guard next() == UInt8(ascii: "\"") else { throw Self.malformed }
      let name = try value()
      try take(UInt8(ascii: ":"))
      let start = next() == nil ? bytes.count : index
      let found = try value()
      guard index > start else { throw Self.malformed }
      // The envelope's own names hold no escapes; any other name is not one of them.
      members[String(decoding: name.dropFirst().dropLast(), as: UTF8.self)] = found
      guard let separator = next() else { throw Self.malformed }
      index += 1
      if separator == UInt8(ascii: "}") { return members }
      guard separator == UInt8(ascii: ",") else { throw Self.malformed }
    }
  }

  /// Passes over one value and returns its bytes.
  private mutating func value() throws -> UnsafeBufferPointer<UInt8> {
    skipSpace()
    let start = index
    var depth = 0
    scan: while index < bytes.count {
      switch bytes[index] {
      case UInt8(ascii: "\""):
        try passString()
        if depth == 0 { break scan }
      case UInt8(ascii: "{"), UInt8(ascii: "["):
        depth += 1
        index += 1
      case UInt8(ascii: "}"), UInt8(ascii: "]"):
        // The end of what holds a number or a word.
        if depth == 0 { break scan }
        depth -= 1
        index += 1
        if depth == 0 { break scan }
      case UInt8(ascii: ",") where depth == 0, UInt8(ascii: " ") where depth == 0, UInt8(ascii: "\n") where depth == 0,
           UInt8(ascii: "\r") where depth == 0, UInt8(ascii: "\t") where depth == 0:
        break scan
      default:
        index += 1
      }
    }
    guard depth == 0, index > start else { throw Self.malformed }
    return UnsafeBufferPointer(rebasing: bytes[start..<index])
  }

  /// Passes over a string: to the first quote after it opens with an even
  /// number of backslashes before it.
  private mutating func passString() throws {
    var from = index + 1
    while from < bytes.count, let base = bytes.baseAddress,
          let found = memchr(base + from, Int32(UInt8(ascii: "\"")), bytes.count - from) {
      let quote = UnsafeRawPointer(base).distance(to: UnsafeRawPointer(found))
      var before = quote
      while before > from, bytes[before - 1] == UInt8(ascii: "\\") { before -= 1 }
      if (quote - before).isMultiple(of: 2) {
        index = quote + 1
        return
      }
      from = quote + 1
    }
    throw Self.malformed
  }

  private mutating func take(_ byte: UInt8) throws {
    guard next() == byte else { throw Self.malformed }
    index += 1
  }

  /// The next byte that is not space, left where it is.
  private mutating func next() -> UInt8? {
    skipSpace()
    return index < bytes.count ? bytes[index] : nil
  }

  private mutating func skipSpace() {
    while index < bytes.count, [0x20, 0x0A, 0x0D, 0x09].contains(bytes[index]) { index += 1 }
  }
}
