import Foundation
import WovenLibrary
import WovenProtocol

/// An app's HTML as agents give it and read it. An app carries everything it
/// uses, because it runs offline and nothing it loads may reach the network: a
/// local file it names by absolute path is embedded as a `data:` URI when it is
/// saved, and a long `data:` URI reads back as a short `woven-asset:` stand-in
/// that a later edit turns back into the bytes.
package enum AppHTML {
  /// The most an app's document may be, its files embedded.
  package static let limit = DocumentLimits.maximumNoteBytes
  /// `data:` URIs at least this long read back as stand-ins.
  package static let abbreviatedLength = 2_048

  /// The types of what an app may embed, by extension.
  private static let types: [String: String] = [
    "png": "image/png", "jpg": "image/jpeg", "jpeg": "image/jpeg", "gif": "image/gif", "webp": "image/webp",
    "avif": "image/avif", "svg": "image/svg+xml", "bmp": "image/bmp", "ico": "image/x-icon",
    "mp3": "audio/mpeg", "wav": "audio/wav", "ogg": "audio/ogg", "oga": "audio/ogg", "opus": "audio/ogg",
    "m4a": "audio/mp4", "aac": "audio/aac", "flac": "audio/flac",
    "mp4": "video/mp4", "m4v": "video/mp4", "webm": "video/webm", "mov": "video/quicktime",
    "woff": "font/woff", "woff2": "font/woff2", "ttf": "font/ttf", "otf": "font/otf",
    "js": "text/javascript", "mjs": "text/javascript", "css": "text/css", "json": "application/json",
    "wasm": "application/wasm", "csv": "text/csv", "txt": "text/plain",
  ]

  /// Absolute local paths with one of those extensions: in quotes (HTML
  /// attributes, CSS, JavaScript strings and backticks), or bare in CSS
  /// `url(...)`. A path that starts with `//` is a protocol-relative URL.
  private static let references: NSRegularExpression = {
    let extensions = types.keys.sorted { $0.count > $1.count }.joined(separator: "|")
    return try! NSRegularExpression(pattern: #"(["'`])(/(?!/)(?:(?!\1)[^\r\n]){0,2048}?\.(?:"# + extensions + #"))\1"#
      + #"|url\(\s*(/(?!/)[^\s"'`()]{0,2048}?\.(?:"# + extensions + #"))\s*\)"#, options: [.caseInsensitive])
  }()

  private static let dataURIs = try! NSRegularExpression(
    pattern: #"data:[a-z0-9.+-]+/[a-z0-9.+-]+(?:;[a-z0-9.+-]+=[^;,\s"'`()<>]*)*;base64,[a-z0-9+/]+=*"#, options: [.caseInsensitive])
  private static let standIns = try! NSRegularExpression(pattern: #"woven-asset:([0-9a-f]{32})"#)

  /// One `data:` URI read back as a stand-in.
  package struct Asset: Equatable, Sendable {
    package var standIn: String
    package var type: String
    package var bytes: Int
  }

  /// The HTML a `create_artifact` or `edit_artifact` call gives as `html` or
  /// `path`, nil when it gives neither. `readingDisk` false (see `ToolRequest.hasFilesHere`)
  /// refuses a `path`.
  package static func authored(_ arguments: Arguments, readingDisk: Bool) throws -> String? {
    let path = arguments.optionalString("path").flatMap { $0.isEmpty ? nil : $0 }
    let html = arguments.optionalString("html").flatMap { $0.isEmpty && path != nil ? nil : $0 }
    switch (html, path) {
    case (nil, nil): return nil
    case (let html?, nil): return html
    case (_?, _?): throw ToolFailure("Give `html` or `path`, not both.")
    case (nil, let path?):
      guard readingDisk else { throw ToolFailure("You have no files on this machine, so give the HTML itself as `html`.") }
      let given = (path as NSString).expandingTildeInPath
      guard given.hasPrefix("/") else { throw ToolFailure("Give `path` as an absolute path; \(path) is not one.") }
      guard let expanded = outsideHiddenFolders(given) else {
        throw ToolFailure("\(path) is hidden or in a hidden folder, where keys and settings are kept. An app reads nothing there.")
      }
      guard let attributes = try? FileManager.default.attributesOfItem(atPath: expanded),
            attributes[.type] as? FileAttributeType == .typeRegular,
            let size = (attributes[.size] as? NSNumber)?.intValue else { throw ToolFailure("There is no file at \(path).") }
      guard size <= limit else { throw ToolFailure("\(path) is over 4 MB, the most an app may be.") }
      guard let data = FileManager.default.contents(atPath: expanded) else { throw ToolFailure("\(path) could not be read.") }
      guard let html = String(data: data, encoding: .utf8) else { throw ToolFailure("\(path) is not UTF-8 text.") }
      return html
    }
  }

  /// The HTML to save: its stand-ins turned back into the `data:` URIs of
  /// `saved` (the app's HTML now), then each local file it names embedded.
  /// `missing` are the paths it names that were not embedded: missing,
  /// unreadable, or (for an image) not an image. `readingDisk` false (see
  /// `ToolRequest.hasFilesHere`) reads nothing.
  package static func prepared(_ html: String, saved: String?, readingDisk: Bool) throws -> (html: String, missing: [String]) {
    let restored = try expanded(html, from: saved ?? "")
    guard restored.utf8.count <= limit else { throw tooLarge }
    let source = restored as NSString
    var embedded: [String: String] = [:]
    var missing: [String] = []
    var size = restored.utf8.count
    var pieces: [String] = []
    var cursor = 0
    for match in references.matches(in: restored, range: NSRange(location: 0, length: source.length)) {
      let range = match.range(at: 2).location != NSNotFound ? match.range(at: 2) : match.range(at: 3)
      let path = source.substring(with: range)
      if embedded[path] == nil, !missing.contains(path) {
        if readingDisk, let uri = dataURI(path) { embedded[path] = uri } else { missing.append(path) }
      }
      guard let uri = embedded[path] else { continue }
      size += uri.utf8.count - path.utf8.count
      guard size <= limit else { throw tooLarge }
      pieces.append(source.substring(with: NSRange(location: cursor, length: range.location - cursor)))
      pieces.append(uri)
      cursor = NSMaxRange(range)
    }
    pieces.append(source.substring(from: cursor))
    return (pieces.joined(), missing)
  }

  /// The HTML as an agent reads it: each long `data:` URI as its stand-in.
  package static func abbreviated(_ html: String) -> (html: String, assets: [Asset]) {
    let source = html as NSString
    var assets: [Asset] = []
    var pieces: [String] = []
    var cursor = 0
    for match in dataURIs.matches(in: html, range: NSRange(location: 0, length: source.length))
    where match.range.length >= abbreviatedLength {
      let uri = source.substring(with: match.range)
      let standIn = standIn(uri)
      if !assets.contains(where: { $0.standIn == standIn }) {
        let type = String(uri.dropFirst(5).prefix { $0 != ";" })
        let base64 = uri.drop { $0 != "," }.dropFirst()
        let padding = base64.reversed().prefix { $0 == "=" }.count
        assets.append(Asset(standIn: standIn, type: type, bytes: base64.count / 4 * 3 - padding))
      }
      pieces.append(source.substring(with: NSRange(location: cursor, length: match.range.location - cursor)))
      pieces.append(standIn)
      cursor = NSMaxRange(match.range)
    }
    pieces.append(source.substring(from: cursor))
    return (pieces.joined(), assets)
  }

  private static let tooLarge = ToolFailure("The app would be over 4 MB with its files embedded. Use smaller or fewer files.")

  /// `html` with each stand-in replaced by the `data:` URI it stands for in
  /// `saved`. It stops once the result would be over `limit`, so repeating a
  /// stand-in cannot make it large.
  private static func expanded(_ html: String, from saved: String) throws -> String {
    let source = html as NSString
    let matches = standIns.matches(in: html, range: NSRange(location: 0, length: source.length))
    guard !matches.isEmpty else { return html }
    let savedSource = saved as NSString
    var known: [String: String] = [:]
    for match in dataURIs.matches(in: saved, range: NSRange(location: 0, length: savedSource.length)) {
      let uri = savedSource.substring(with: match.range)
      known[standIn(uri)] = uri
    }
    var pieces: [String] = []
    var cursor = 0
    var size = html.utf8.count
    for match in matches {
      let standIn = source.substring(with: match.range)
      guard let uri = known[standIn] else {
        throw ToolFailure("\(standIn) is not in this app. Keep the `woven-asset:` stand-ins `read_artifact` gave as they are, "
                          + "or embed the file again by its absolute path.")
      }
      size += uri.utf8.count - standIn.utf8.count
      guard size <= limit else { throw tooLarge }
      pieces.append(source.substring(with: NSRange(location: cursor, length: match.range.location - cursor)))
      pieces.append(uri)
      cursor = NSMaxRange(match.range)
    }
    pieces.append(source.substring(from: cursor))
    return pieces.joined()
  }

  private static func standIn(_ uri: String) -> String {
    "woven-asset:" + Library.digest(of: Data(uri.utf8)).prefix(32)
  }

  /// `path` with its links resolved, unless it or a folder it is in is hidden
  /// (`.ssh`, `.aws`, `.env`, `.config`, …), where keys and settings are kept:
  /// a file an app embeds comes back to the agent that reads or previews it.
  private static func outsideHiddenFolders(_ path: String) -> String? {
    let resolved = (path as NSString).resolvingSymlinksInPath
    for candidate in [path, resolved] where (candidate as NSString).pathComponents.contains(where: { $0.hasPrefix(".") }) {
      return nil
    }
    return resolved
  }

  /// A regular file of at most `limit` as a data URI, typed by its extension;
  /// an image must also be one. A path written percent-encoded (`my%20file.png`)
  /// is read decoded when it is not found as written. Nil otherwise.
  private static func dataURI(_ written: String) -> String? {
    guard let type = types[(written as NSString).pathExtension.lowercased()] else { return nil }
    let candidates = [written] + (written.removingPercentEncoding.map { $0 == written ? [] : [$0] } ?? [])
    guard let path = candidates.lazy.compactMap(outsideHiddenFolders).first(where: { FileManager.default.fileExists(atPath: $0) }),
          let attributes = try? FileManager.default.attributesOfItem(atPath: path),
          attributes[.type] as? FileAttributeType == .typeRegular,
          let size = (attributes[.size] as? NSNumber)?.intValue, size <= limit,
          let handle = FileHandle(forReadingAtPath: path) else { return nil }
    defer { try? handle.close() }
    guard let data = try? handle.read(upToCount: limit + 1), data.count <= limit else { return nil }
    if type.hasPrefix("image/") {
      guard let sniffed = VisualReplies.imageType(data) else { return nil }
      return "data:\(sniffed);base64," + data.base64EncodedString()
    }
    return "data:\(type);base64," + data.base64EncodedString()
  }
}
