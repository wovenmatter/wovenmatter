import Foundation
import WovenProtocol
#if os(Linux)
import Glibc
#else
import Darwin
#endif

/// A short HTTP MagicDNS name can resolve differently on another network.
/// Pin it to its Tailscale address before sharing. Never change a TLS host.
public func modelServerAddress(_ address: String, lookup: @Sendable (String) async -> [String] = lookupIPv4) async -> String {
  guard var parts = URLComponents(string: address), parts.scheme?.lowercased() == "http",
        let host = parts.host, !isLoopbackHost(host), host.contains(where: \.isLetter),
        host.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }) else { return address }
  let addresses = await lookup(host)
  guard let first = addresses.first, ConnectionCode(address: first) != nil,
        addresses.allSatisfy({ $0 == first }) else { return address }
  parts.host = first
  return parts.string ?? address
}

/// Use the system resolver so Tailscale can supply its search domain and
/// split DNS. Keep the blocking lookup off the cooperative executor.
public func lookupIPv4(_ name: String) async -> [String] {
  await withCheckedContinuation { continuation in
    DispatchQueue.global(qos: .userInitiated).async {
      var hints = addrinfo()
      hints.ai_family = AF_INET
      #if os(Linux)
      hints.ai_socktype = Int32(SOCK_STREAM.rawValue)
      #else
      hints.ai_socktype = SOCK_STREAM
      #endif
      var head: UnsafeMutablePointer<addrinfo>?
      guard getaddrinfo(name, nil, &hints, &head) == 0, let head else {
        return continuation.resume(returning: [])
      }
      defer { freeaddrinfo(head) }
      var addresses: [String] = []
      var next: UnsafeMutablePointer<addrinfo>? = head
      while let info = next?.pointee {
        next = info.ai_next
        var bytes = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
        if getnameinfo(info.ai_addr, info.ai_addrlen, &bytes, socklen_t(bytes.count), nil, 0, NI_NUMERICHOST) == 0 {
          addresses.append(String(decoding: bytes.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self))
        }
      }
      continuation.resume(returning: addresses)
    }
  }
}
