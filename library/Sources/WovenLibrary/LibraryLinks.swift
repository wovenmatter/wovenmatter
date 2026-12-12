import Foundation

/// A web link found in a message's text.
public struct LibraryLink: Equatable, Sendable {
  public let url: String
  /// The link's own text, or the address when it has none.
  public let title: String
}

/// What counts as a link in the Library: an `http` or `https` address
/// written in a message, as a Markdown link or image, a reference-style
/// definition (the way agents list the sources they cite), an autolink in
/// angle brackets, or a bare URL.
///
/// Not links: anything in fenced code or inline code; other schemes
/// (`file:`, `sandbox:`, `mailto:`, `data:`); paths; addresses without a
/// scheme (`www.example.com`); addresses on the machine itself (`localhost`,
/// loopback); and the names reserved for examples (`example.com`, `.test`).
public enum LibraryLinks {
  public static let maximumPerMessage = 200

  /// Indexed candidates in reverse message order. Only a GitHub pull request
  /// path counts, including links to its files, commits or comments.
  static func pullRequestNumber(_ links: String) -> Int? {
    for link in links.split(separator: "\n") {
      guard let match = link.prefixMatch(of: #/(?i)https?://github\.com/[a-z0-9-]+/[a-z0-9_.-]+/pull/([1-9][0-9]*)(?:[/?#]|$)/#),
            let number = Int(match.1) else { continue }
      return number
    }
    return nil
  }

  /// The links in `content`, in the order they appear, each address once,
  /// with the first text any of its Markdown links gives it.
  public static func links(in content: String) -> [LibraryLink] {
    let text = prose(String(content.prefix(1_000_000)))
    let ns = text as NSString
    let full = NSRange(location: 0, length: ns.length)
    // Each address with where it first appears and its title, if any.
    var found: [String: (location: Int, title: String?)] = [:]
    var claimed: [NSRange] = []

    func add(_ raw: String, title: String?, at location: Int) {
      guard let url = webAddress(raw) else { return }
      // Text such as "1" or "[2]" only numbers a citation; the address says more.
      let label = title.map(cleanTitle).flatMap { $0.rangeOfCharacter(from: .letters) == nil || $0 == url ? nil : $0 }
      if let existing = found[url] {
        found[url] = (min(existing.location, location), existing.title ?? label)
      } else if found.count < maximumPerMessage {
        found[url] = (location, label)
      }
    }
    func each(_ regex: NSRegularExpression?, _ visit: (NSTextCheckingResult) -> Void) {
      guard let regex else { return }
      // Linux Foundation declares this enumeration callback as escaping.
      withoutActuallyEscaping(visit) { visit in
        regex.enumerateMatches(in: text, range: full) { match, _, _ in if let match { visit(match) } }
      }
    }
    func group(_ match: NSTextCheckingResult, _ index: Int) -> String? {
      let range = match.range(at: index)
      return range.location == NSNotFound ? nil : ns.substring(with: range)
    }

    each(Patterns.inline) { match in
      claimed.append(match.range)
      guard let destination = group(match, 2) else { return }
      add(destination, title: group(match, 1), at: match.range.location)
    }
    each(Patterns.reference) { match in
      claimed.append(match.range)
      guard let destination = group(match, 2) else { return }
      let label = group(match, 1) ?? ""
      let quoted = group(match, 3) ?? group(match, 4) ?? group(match, 5)
      // A footnote's label ("^2") only numbers the source.
      let named = label.hasPrefix("^") ? nil : label
      add(destination, title: quoted ?? named, at: match.range.location)
    }
    // Bare URLs and <autolinks>, outside the links above.
    claimed.sort { $0.location < $1.location }
    var next = 0
    each(Patterns.bare) { match in
      while next < claimed.count, NSMaxRange(claimed[next]) <= match.range.location { next += 1 }
      if next < claimed.count, NSIntersectionRange(claimed[next], match.range).length > 0 { return }
      add(trimmed(ns.substring(with: match.range)), title: nil, at: match.range.location)
    }

    return found.sorted { $0.value.location < $1.value.location }
      .map { LibraryLink(url: $0.key, title: $0.value.title ?? $0.key) }
  }

  /// Compiled once: every message saved or received is read with them.
  private enum Patterns {
    /// [text](url "title") and ![alt](url); the text may hold one level of
    /// brackets, as citations like [[1]](url) do.
    nonisolated(unsafe) static let inline = try? NSRegularExpression(pattern: #"!?\[((?:[^\[\]\n]|\[[^\[\]\n]*\])*)\]\(\s*(<[^>\n]+>|(?:[^\s()]|\([^()\s]*\))+)(?:\s+(?:"[^"\n]*"|'[^'\n]*'))?\s*\)"#)
    /// [label]: url "title", the reference definitions sources are listed in.
    nonisolated(unsafe) static let reference = try? NSRegularExpression(pattern: #"(?m)^[ \t]{0,3}\[([^\[\]\n]+)\]:[ \t]*(<[^>\n]+>|\S+)(?:[ \t]+(?:"([^"\n]*)"|'([^'\n]*)'|\(([^()\n]*)\)))?[ \t]*$"#)
    nonisolated(unsafe) static let bare = try? NSRegularExpression(pattern: #"(?i)\bhttps?://[^\s<>"'`\[\]{}|\\^]+"#)
    /// `code` and ``code with ` inside``: a run of backticks closed by a run of the same length.
    nonisolated(unsafe) static let code = try? NSRegularExpression(pattern: #"(?<!`)(`+)(?!`)(?:.|\n(?!\n))*?(?<!`)\1(?!`)"#)
  }

  /// The text with fenced code blocks and inline code spans blanked out.
  static func prose(_ text: String) -> String {
    var lines: [Substring] = []
    var fence: (character: Character, length: Int)?
    for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
      let stripped = line.drop { $0 == " " }
      let indent = line.count - stripped.count
      let marker = stripped.first.flatMap { $0 == "`" || $0 == "~" ? $0 : nil }
      let run = marker.map { character in stripped.prefix { $0 == character }.count } ?? 0
      if let open = fence {
        // A closing fence: the same character, at least as long, and nothing after it.
        if indent < 4, marker == open.character, run >= open.length,
           stripped.dropFirst(run).allSatisfy(\.isWhitespace) {
          fence = nil
        }
        lines.append("")
      } else if indent < 4, let marker, run >= 3, !(marker == "`" && stripped.dropFirst(run).contains("`")) {
        fence = (marker, run)
        lines.append("")
      } else {
        lines.append(line)
      }
    }
    let joined = lines.joined(separator: "\n")
    guard let spans = Patterns.code else { return joined }
    return spans.stringByReplacingMatches(in: joined, range: NSRange(joined.startIndex..., in: joined), withTemplate: " ")
  }

  /// A bare URL without the punctuation that ends the sentence around it,
  /// or a closing parenthesis it did not open.
  static func trimmed(_ raw: String) -> String {
    var url = raw
    while let last = url.last {
      if ".,;:!?*_~".contains(last) {
        url.removeLast()
      } else if last == ")", url.filter({ $0 == ")" }).count > url.filter({ $0 == "(" }).count {
        url.removeLast()
      } else {
        break
      }
    }
    return url
  }

  /// The address when it is a web address on the internet, else nil.
  static func webAddress(_ raw: String) -> String? {
    var url = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    if url.hasPrefix("<"), url.hasSuffix(">") { url = String(url.dropFirst().dropLast()) }
    guard url.utf8.count <= 8192, !url.contains(where: \.isNewline),
          let components = URLComponents(string: url),
          let scheme = components.scheme?.lowercased(), scheme == "http" || scheme == "https",
          let host = components.host?.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "[].")),
          !host.isEmpty, !local(host), !reserved(host)
    else { return nil }
    return url
  }

  private static func local(_ host: String) -> Bool {
    host == "localhost" || host.hasSuffix(".localhost") || host == "0.0.0.0" || host == "::1"
      || host.hasPrefix("127.")
  }

  /// The names RFC 2606 keeps for examples and tests.
  private static func reserved(_ host: String) -> Bool {
    let examples = ["example.com", "example.net", "example.org"]
    if examples.contains(where: { host == $0 || host.hasSuffix("." + $0) }) { return true }
    return ["example", "test", "invalid"].contains { host == $0 || host.hasSuffix("." + $0) }
  }

  private static func cleanTitle(_ raw: String) -> String {
    let words = raw.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    return String(words.trimmingCharacters(in: CharacterSet(charactersIn: "*_`~ ")).prefix(512))
  }
}
