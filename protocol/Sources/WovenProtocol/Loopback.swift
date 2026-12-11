import Foundation

/// The web address a browser on another machine of the tailnet uses for a
/// page that an agent on the machine at `host` serves on its own loopback
/// (`localhost`, `127.0.0.1`, `0.0.0.0`, `::1`, `::`), with or without
/// `http://`: the same address with `host` in its place. Nil for any other.
public func loopbackURL(_ address: String, reachedAt host: String) -> String? {
  let address = address.trimmingCharacters(in: .whitespaces)
  guard var parts = URLComponents(string: address.contains("://") ? address : "http://" + address),
        let scheme = parts.scheme?.lowercased(), scheme == "http" || scheme == "https",
        let named = parts.host?.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "[]")),
        named == "localhost" || named.hasSuffix(".localhost") || ["0.0.0.0", "::1", "::"].contains(named)
          || (named.hasPrefix("127.") && named.split(separator: ".").count == 4 && named.allSatisfy { $0.isNumber || $0 == "." })
  else { return nil }
  parts.host = host
  return parts.string
}
