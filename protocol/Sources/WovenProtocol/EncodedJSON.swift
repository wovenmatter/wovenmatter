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

/// Finds the members of a JSON object in one pass, without building what they
/// hold, so an envelope is read without reading what it carries. All of it is
/// checked to be JSON, what no one asks for included: nothing acts on a
/// message that is not one.
struct JSONMembers {
  /// How deep objects and arrays may lie in each other, as `JSONDecoder` has it.
  private static let deepest = 512
  private let bytes: UnsafeBufferPointer<UInt8>
  private var index = 0

  private init(bytes: UnsafeBufferPointer<UInt8>) { self.bytes = bytes }

  /// The members of the object that is all of `bytes`, by name. Of two with
  /// the same name the first counts, as it does for `JSONDecoder`.
  static func read(_ bytes: UnsafeBufferPointer<UInt8>) throws -> [String: UnsafeBufferPointer<UInt8>] {
    var reader = JSONMembers(bytes: bytes)
    var members: [String: UnsafeBufferPointer<UInt8>] = [:]
    try reader.take(UInt8(ascii: "{"))
    if reader.next() == UInt8(ascii: "}") {
      reader.index += 1
    } else {
      while true {
        let name = try reader.name()
        let value = try reader.value()
        if members[name] == nil { members[name] = value }
        if reader.next() == UInt8(ascii: "}") { break }
        try reader.take(UInt8(ascii: ","))
      }
      reader.index += 1
    }
    guard reader.next() == nil else { throw malformed }
    return members
  }

  private static let malformed = DecodingError.dataCorrupted(.init(codingPath: [], debugDescription: "A message is one JSON object"))

  /// Passes over a member's name and the colon after it.
  private mutating func name() throws -> String {
    guard next() == UInt8(ascii: "\"") else { throw Self.malformed }
    let start = index
    let escaped = try passString()
    let name = UnsafeBufferPointer(rebasing: bytes[start..<index])
    try take(UInt8(ascii: ":"))
    return escaped ? try Wire.decoder.decode(String.self, from: Data(name))
      : String(decoding: name.dropFirst().dropLast(), as: UTF8.self)
  }

  /// Passes over one value and returns its bytes.
  private mutating func value() throws -> UnsafeBufferPointer<UInt8> {
    var first = next()
    let start = index
    /// What the value read now lies in, outermost first: true for an object.
    var within: [Bool] = []
    reading: while true {
      switch first {
      case UInt8(ascii: "\""):
        _ = try passString()
      case UInt8(ascii: "{"), UInt8(ascii: "["):
        let isObject = first == UInt8(ascii: "{")
        index += 1
        if next() == (isObject ? UInt8(ascii: "}") : UInt8(ascii: "]")) {
          index += 1
        } else {
          // The envelope's own object is one more.
          guard within.count + 1 < Self.deepest else { throw Self.malformed }
          within.append(isObject)
          if isObject { try passName() }
          first = next()
          continue reading
        }
      case UInt8(ascii: "t"): try pass("true")
      case UInt8(ascii: "f"): try pass("false")
      case UInt8(ascii: "n"): try pass("null")
      default: try passNumber()
      }
      // A value has ended, and with it perhaps those it is the last of.
      while let isObject = within.last {
        let separator = next()
        index += 1
        if separator == UInt8(ascii: ",") {
          if isObject { try passName() }
          first = next()
          continue reading
        }
        guard separator == (isObject ? UInt8(ascii: "}") : UInt8(ascii: "]")) else { throw Self.malformed }
        within.removeLast()
      }
      return UnsafeBufferPointer(rebasing: bytes[start..<index])
    }
  }

  private mutating func passName() throws {
    guard next() == UInt8(ascii: "\"") else { throw Self.malformed }
    _ = try passString()
    try take(UInt8(ascii: ":"))
  }

  /// Passes over the string that starts here. Whether it holds an escape.
  private mutating func passString() throws -> Bool {
    var escaped = false
    index += 1
    while index < bytes.count {
      passPlainText()
      guard index < bytes.count else { break }
      let byte = bytes[index]
      index += 1
      if byte == UInt8(ascii: "\"") { return escaped }
      guard byte >= 0x20 else { throw Self.malformed }
      guard byte == UInt8(ascii: "\\") else { continue }
      escaped = true
      guard index < bytes.count else { break }
      let kind = bytes[index]
      index += 1
      switch kind {
      case UInt8(ascii: "\""), UInt8(ascii: "\\"), UInt8(ascii: "/"), UInt8(ascii: "b"), UInt8(ascii: "f"), UInt8(ascii: "n"),
           UInt8(ascii: "r"), UInt8(ascii: "t"):
        break
      case UInt8(ascii: "u"):
        guard bytes.count - index >= 4, bytes[index..<index + 4].allSatisfy(Self.isHexDigit) else {
          throw Self.malformed
        }
        index += 4
      default: throw Self.malformed
      }
    }
    throw Self.malformed
  }

  /// Passes over text eight bytes at a time, for as long as none of the eight
  /// is a quote, a backslash or a control character.
  private mutating func passPlainText() {
    let each: UInt64 = 0x0101_0101_0101_0101, high = each << 7
    let raw = UnsafeRawBufferPointer(bytes)
    while bytes.count - index >= 8 {
      let eight = raw.loadUnaligned(fromByteOffset: index, as: UInt64.self)
      let quote = eight ^ (each &* UInt64(UInt8(ascii: "\""))), backslash = eight ^ (each &* UInt64(UInt8(ascii: "\\")))
      // The high bit of a byte is set where it is below 0x20, or zero in the other two.
      let found = (eight &- each &* 0x20) & ~eight | (quote &- each) & ~quote | (backslash &- each) & ~backslash
      guard found & high == 0 else { return }
      index += 8
    }
  }

  private static func isHexDigit(_ byte: UInt8) -> Bool {
    UInt8(ascii: "0")...UInt8(ascii: "9") ~= byte || UInt8(ascii: "a")...UInt8(ascii: "f") ~= byte | 0x20
  }

  private mutating func passNumber() throws {
    if index < bytes.count, bytes[index] == UInt8(ascii: "-") { index += 1 }
    if index < bytes.count, bytes[index] == UInt8(ascii: "0") { index += 1 } else { try passDigits() }
    if index < bytes.count, bytes[index] == UInt8(ascii: ".") {
      index += 1
      try passDigits()
    }
    if index < bytes.count, bytes[index] | 0x20 == UInt8(ascii: "e") {
      index += 1
      if index < bytes.count, bytes[index] == UInt8(ascii: "+") || bytes[index] == UInt8(ascii: "-") { index += 1 }
      try passDigits()
    }
  }

  /// Passes over one digit or more.
  private mutating func passDigits() throws {
    let start = index
    while index < bytes.count, UInt8(ascii: "0")...UInt8(ascii: "9") ~= bytes[index] { index += 1 }
    guard index > start else { throw Self.malformed }
  }

  private mutating func pass(_ word: StaticString) throws {
    let count = word.utf8CodeUnitCount
    guard bytes.count - index >= count, let base = bytes.baseAddress, memcmp(base + index, word.utf8Start, count) == 0 else {
      throw Self.malformed
    }
    index += count
  }

  private mutating func take(_ byte: UInt8) throws {
    guard next() == byte else { throw Self.malformed }
    index += 1
  }

  /// The next byte that is not space, left where it is.
  private mutating func next() -> UInt8? {
    while index < bytes.count {
      let byte = bytes[index]
      guard byte == 0x20 || byte == 0x0A || byte == 0x0D || byte == 0x09 else { return byte }
      index += 1
    }
    return nil
  }
}
