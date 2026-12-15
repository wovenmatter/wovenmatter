import Foundation
import WovenProtocol

/// A file a bot handed back: its path in the bot's files and the bytes the
/// bots runtime read there. A bot's files are in its container, not on this
/// machine's disk, so the runtime reads them, as the bot's own tools do, and
/// sends them with the call.
package struct BotFile: Sendable, Hashable {
  package var path: String
  package var data: Data

  package init(path: String, data: Data) {
    self.path = path
    self.data = data
  }
}

/// The files agents hand the person (`send_file`): read where the agent runs,
/// stored in the content store by digest, and attached to the agent's message
/// in its chat, as an `Attachment` like the files the person attaches.
package enum HandedFiles {
  /// The largest file an agent may hand back: the same as the person may attach.
  package static let limit = 25 << 20

  /// A file ready to attach: its name, type and bytes.
  package struct Prepared: Sendable, Hashable {
    package var name: String
    package var mimeType: String
    package var data: Data
  }

  /// The file a `send_file` call names: on this machine for a session, or the
  /// bytes the bots runtime read from the bot's files.
  package static func file(_ arguments: Arguments, botFile: BotFile?, fromBot: Bool) throws -> Prepared {
    let path = try arguments.string("path")
    let given = arguments.optionalString("name")?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    let data: Data
    if fromBot {
      // The runtime reads the path the bot gave; anything else is not this call's file.
      guard let botFile, botFile.path == path else { throw ToolFailure("\(path) could not be read from your files.") }
      guard botFile.data.count <= limit else { throw tooLarge(path, size: botFile.data.count) }
      data = botFile.data
    } else {
      data = try read(path)
    }
    let name = try self.name(given.isEmpty ? (path as NSString).lastPathComponent : given)
    return Prepared(name: name, mimeType: mimeType(name: name, data: data), data: data)
  }

  /// A regular file on this machine, of at most `limit`.
  private static func read(_ path: String) throws -> Data {
    let expanded = (path as NSString).expandingTildeInPath
    guard expanded.hasPrefix("/") else { throw ToolFailure("Give `path` as an absolute path; \(path) is not one.") }
    let resolved = (expanded as NSString).resolvingSymlinksInPath
    guard let attributes = try? FileManager.default.attributesOfItem(atPath: resolved) else {
      throw ToolFailure("There is no file at \(path).")
    }
    guard attributes[.type] as? FileAttributeType == .typeRegular,
          let size = (attributes[.size] as? NSNumber)?.intValue else {
      throw ToolFailure("\(path) is not a file. Send one file at a time; put a folder in a zip archive first.")
    }
    guard size <= limit else { throw tooLarge(path, size: size) }
    guard let handle = FileHandle(forReadingAtPath: resolved) else { throw ToolFailure("\(path) could not be read.") }
    defer { try? handle.close() }
    guard let data = try? handle.read(upToCount: limit + 1) ?? Data() else { throw ToolFailure("\(path) could not be read.") }
    guard data.count <= limit else { throw tooLarge(path, size: data.count) }
    return data
  }

  private static func tooLarge(_ path: String, size: Int) -> ToolFailure {
    ToolFailure("\(path) is \(megabytes(size)); a file you send can be at most 25 MB. "
                + "Make it smaller (compress it, or split it), or tell the person where it is.")
  }

  private static func megabytes(_ size: Int) -> String {
    String(format: "%.1f MB", Double(size) / Double(1 << 20))
  }

  /// The name the file is shown and saved under: one path component, at most 255 characters.
  package static func name(_ raw: String) throws -> String {
    let cleaned = String(raw.map { "/\\\0".contains($0) || $0.isNewline ? "_" : $0 })
      .trimmingCharacters(in: .whitespacesAndNewlines)
    guard !cleaned.isEmpty, cleaned != ".", cleaned != ".." else { throw ToolFailure("Give the file a `name`.") }
    guard cleaned.count <= 255 else { throw ToolFailure("Give a `name` of at most 255 characters.") }
    return cleaned
  }

  /// The file's type: an image by its bytes, else by its name's extension.
  package static func mimeType(name: String, data: Data) -> String {
    if let image = VisualReplies.imageType(data) { return image }
    if data.starts(with: Array("%PDF-".utf8)) { return "application/pdf" }
    return types[(name as NSString).pathExtension.lowercased()] ?? "application/octet-stream"
  }

  private static let types: [String: String] = [
    "pdf": "application/pdf", "zip": "application/zip", "gz": "application/gzip", "tar": "application/x-tar",
    "json": "application/json", "xml": "application/xml", "csv": "text/csv", "tsv": "text/tab-separated-values",
    "txt": "text/plain", "log": "text/plain", "md": "text/markdown", "html": "text/html", "htm": "text/html",
    "css": "text/css", "js": "text/javascript", "rtf": "application/rtf", "yaml": "application/yaml",
    "yml": "application/yaml", "doc": "application/msword",
    "docx": "application/vnd.openxmlformats-officedocument.wordprocessingml.document",
    "xls": "application/vnd.ms-excel", "xlsx": "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet",
    "ppt": "application/vnd.ms-powerpoint",
    "pptx": "application/vnd.openxmlformats-officedocument.presentationml.presentation",
    "key": "application/vnd.apple.keynote", "pages": "application/vnd.apple.pages",
    "numbers": "application/vnd.apple.numbers", "odt": "application/vnd.oasis.opendocument.text",
    "ods": "application/vnd.oasis.opendocument.spreadsheet", "epub": "application/epub+zip",
    "png": "image/png", "jpg": "image/jpeg", "jpeg": "image/jpeg", "gif": "image/gif", "webp": "image/webp",
    "heic": "image/heic", "tif": "image/tiff", "tiff": "image/tiff", "svg": "image/svg+xml",
    "mp3": "audio/mpeg", "wav": "audio/wav", "m4a": "audio/mp4", "mp4": "video/mp4", "mov": "video/quicktime",
    "webm": "video/webm",
  ]
}
