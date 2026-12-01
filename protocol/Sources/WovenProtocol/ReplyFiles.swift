import Foundation

// The local files a reply's text links to, which the chat shows as chips
// under the reply. These are paths on the machine the session ran on, read
// from the text; they are not Library items.

/// A local file a message's text links to.
public struct ReplyFile: Equatable, Sendable {
  /// The link as written: a path, `file://` or `sandbox:` URL.
  public let source: String
  public let title: String
  /// Named like an image, for its icon.
  public let isImage: Bool

  public init(source: String, title: String) {
    self.source = source
    let label = title.trimmingCharacters(in: .whitespacesAndNewlines)
    self.title = label.isEmpty ? "Attachment" : label
    let ext = (ReplyFiles.path(source).map { ($0 as NSString).pathExtension } ?? "").lowercased()
    self.isImage = ReplyFiles.imageExtensions.contains(ext)
  }
}

public enum ReplyFiles {
  public static let maximumPerMessage = 200
  static let imageExtensions: Set<String> = [
    "png", "jpg", "jpeg", "gif", "webp", "heic", "heif", "avif", "bmp", "tif", "tiff", "svg",
  ]

  /// The local path a file link names, or nil when it names none.
  public static func path(_ source: String) -> String? {
    guard !source.contains("\0"), let url = URL(string: source),
      [nil, "file", "sandbox"].contains(url.scheme?.lowercased()),
      url.host == nil || url.host == "" || url.host == "localhost"
    else { return nil }
    let path = url.path
    guard !path.isEmpty, !path.contains("\0") else { return nil }
    return path
  }

  /// The local files `content` links to, in Markdown links, reference
  /// definitions, bare `file://` and `sandbox:` URLs and `MEDIA:` lines,
  /// outside fenced code.
  public static func files(in content: String) -> [ReplyFile] {
    let text = String(content.prefix(1_000_000)).replacingOccurrences(
      of: #"(?s)```.*?```|~~~.*?~~~"#, with: "", options: .regularExpression)
    let full = NSRange(text.startIndex..<text.endIndex, in: text)
    var results: [ReplyFile] = []
    var seen = Set<String>()
    var markdownRanges: [NSRange] = []
    func append(_ raw: String, title: String?) {
      let source = raw.trimmingCharacters(in: CharacterSet(charactersIn: "<>"))
      guard !source.isEmpty, source.utf8.count <= 8192, !source.contains("\n"),
        results.count < maximumPerMessage, path(source) != nil
      else { return }
      if URL(string: source)?.scheme == nil, !source.contains("/"), (source as NSString).pathExtension.isEmpty { return }
      guard seen.insert(source).inserted else { return }
      let fallback = URL(string: source)?.lastPathComponent.removingPercentEncoding
      let label = title?.trimmingCharacters(in: .whitespacesAndNewlines)
      results.append(ReplyFile(
        source: source,
        title: String((label?.isEmpty == false ? label! : (fallback?.isEmpty == false ? fallback! : source)).prefix(512))))
    }
    func matches(_ pattern: String, visit: (NSTextCheckingResult) -> Void) {
      guard results.count < maximumPerMessage, let regex = try? NSRegularExpression(pattern: pattern) else { return }
      // Linux Foundation declares this enumeration callback as escaping.
      withoutActuallyEscaping(visit) { visit in
        regex.enumerateMatches(in: text, range: full) { match, _, stop in
          if let match { visit(match) }
          if results.count == maximumPerMessage { stop.pointee = true }
        }
      }
    }
    matches(#"!?\[([^\[\]\n]*)\]\((<[^>\n]+>|(?:[^\s()]|\([^()]*\))+)(?:\s+\"[^\"]*\")?\)"#) { match in
      guard let label = Range(match.range(at: 1), in: text), let source = Range(match.range(at: 2), in: text) else {
        return
      }
      append(String(text[source]), title: String(text[label]))
      markdownRanges.append(match.range)
    }
    matches(#"(?im)^[ \t]*\[[^\[\]\r\n]+\]:[ \t]*(\S+)"#) { match in
      if let range = Range(match.range(at: 1), in: text) { append(String(text[range]), title: nil) }
    }
    var markdownIndex = 0
    matches(#"(?i)\b(?:file:///|sandbox:/)[^\s<>\[\]"']+"#) { match in
      while markdownIndex < markdownRanges.count, NSMaxRange(markdownRanges[markdownIndex]) <= match.range.location {
        markdownIndex += 1
      }
      guard markdownIndex == markdownRanges.count
        || NSIntersectionRange(markdownRanges[markdownIndex], match.range).length == 0,
        let range = Range(match.range, in: text)
      else { return }
      var source = String(text[range]).trimmingCharacters(in: CharacterSet(charactersIn: ".,;!?"))
      var extraClosing = source.reduce(0) { count, character in
        count + (character == ")" ? 1 : character == "(" ? -1 : 0)
      }
      while source.last == ")", extraClosing > 0 {
        source.removeLast()
        extraClosing -= 1
      }
      append(source, title: nil)
    }
    matches(#"(?m)(?:^|\s)MEDIA:\s*([^\s]+)"#) { match in
      if let range = Range(match.range(at: 1), in: text) { append(String(text[range]), title: nil) }
    }
    return results
  }
}
