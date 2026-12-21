import Foundation
import WovenProtocol
import WovenServerCore

/// A manually entered Tailscale IPv4 address or MagicDNS name. Resolve names
/// once and dial the checked numeric address, just like a scanned connection.
public struct MachineAddress: Sendable, Equatable {
  let host: String
  let port: Int

  public init?(_ input: String) {
    let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
    let parts = text.split(separator: ":", omittingEmptySubsequences: false)
    guard parts.count == 1 || parts.count == 2 else { return nil }
    if parts.count == 2 {
      guard parts[1].allSatisfy({ $0.isASCII && $0.isNumber }),
            let value = UInt16(parts[1]), value > 0 else { return nil }
      port = Int(value)
    } else {
      port = wovenPort
    }

    let raw = String(parts[0])
    if let code = ConnectionCode(address: raw, port: port), code.address == raw {
      host = code.address
      return
    }
    // Accept a machine label or its full MagicDNS name, never an arbitrary URL.
    guard !raw.isEmpty, raw.utf8.count <= 254,
          raw.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == ".") }) else { return nil }
    let name = raw.lowercased()
    let labels = name.dropLast(name.hasSuffix(".") ? 1 : 0).split(separator: ".", omittingEmptySubsequences: false)
    guard (labels.count == 1 && !name.hasSuffix(".") && name.contains(where: \.isLetter))
            || (labels.count == 4 && labels.suffix(2) == ["ts", "net"]),
          labels.allSatisfy({ (1...63).contains($0.count) && $0.first != "-" && $0.last != "-" }) else { return nil }
    host = name
  }

  func resolve(using lookup: @Sendable (String) async -> [String] = lookupIPv4) async throws -> ConnectionCode {
    if let code = ConnectionCode(address: host, port: port) { return code }
    let addresses = await lookup(host)
    try Task.checkCancellation()
    guard let code = addresses.lazy.compactMap({ ConnectionCode(address: $0, port: port) }).first else {
      throw DeviceConnectionError.unresolved
    }
    return code
  }
}
