import Foundation

/// Encodes documents exactly as `NoteDocument.encoded()` does, reusing the
/// JSON of each block that has not changed since the last document it
/// encoded. An editor saving on every keystroke then encodes one block, not
/// the whole note.
public final class NoteDocumentEncoder {
  private let encoder = NoteDocument.makeEncoder()
  private var blocks: [String: (block: NoteBlock, json: String)] = [:]

  public init() {}

  public func encode(_ document: NoteDocument) throws -> String {
    let normalized = document.normalized()
    // Sorted keys put "blocks" first unless "artifactState" is present.
    guard normalized.artifactState == nil else { return try normalized.encoded() }
    var shell = normalized
    shell.blocks = []
    let opening = #"{"blocks":[]"#
    guard let shellJSON = String(data: try encoder.encode(shell), encoding: .utf8),
          shellJSON.hasPrefix(opening) else { return try normalized.encoded() }
    var reused: [String: (block: NoteBlock, json: String)] = [:]
    var parts: [String] = []
    parts.reserveCapacity(normalized.blocks.count)
    for block in normalized.blocks {
      if let cached = blocks[block.id], cached.block == block {
        parts.append(cached.json)
        reused[block.id] = cached
      } else {
        guard let json = String(data: try encoder.encode(block), encoding: .utf8) else {
          throw NoteDocumentError.invalidEncoding
        }
        parts.append(json)
        reused[block.id] = (block, json)
      }
    }
    blocks = reused
    return #"{"blocks":["# + parts.joined(separator: ",") + "]" + shellJSON.dropFirst(opening.count)
  }
}
