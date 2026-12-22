import Foundation
import WovenProtocol
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

/// Use the same base URL as Pi Durable's probe, including its default path.
public func modelServerBase(_ address: String) -> String? {
  guard let url = URL(string: address.trimmingCharacters(in: .whitespacesAndNewlines)),
        var parts = URLComponents(url: url.standardized, resolvingAgainstBaseURL: false),
        let scheme = parts.scheme?.lowercased(), let host = parts.host?.lowercased() else { return nil }
  parts.scheme = scheme
  if host.hasPrefix("["), host.hasSuffix("]") {
    var ip = in6_addr()
    var bytes = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
    guard inet_pton(AF_INET6, String(host.dropFirst().dropLast()), &ip) == 1,
          inet_ntop(AF_INET6, &ip, &bytes, socklen_t(bytes.count)) != nil else { return nil }
    let compact = String(decoding: bytes.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
    parts.host = "[\(compact)]"
  } else {
    parts.host = host
  }
  if parts.port == (scheme == "https" ? 443 : 80) { parts.port = nil }
  var path = parts.percentEncodedPath
  while path.hasSuffix("/") { path.removeLast() }
  parts.percentEncodedPath = path.isEmpty ? "/v1" : path
  return parts.url?.absoluteString
}

/// A short HTTP MagicDNS name can resolve differently on another network.
/// Pin it to its Tailscale address before sharing. Never change a TLS host.
public func shortModelServerHost(_ address: String) -> String? {
  guard let parts = URLComponents(string: address), parts.scheme?.lowercased() == "http",
        let host = parts.host, !isLoopbackHost(host), host.contains(where: \.isLetter),
        host.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }) else { return nil }
  return host
}

public func modelServerAddress(_ address: String, lookup: @Sendable (String) async -> [String] = lookupIPv4) async -> String {
  guard let host = shortModelServerHost(address), var parts = URLComponents(string: address) else { return address }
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
      #if canImport(Glibc)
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
