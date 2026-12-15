import Foundation
import WovenLibrary
import WovenProtocol

/// One incomplete file per connection. Each part must follow the last.
/// Only a complete file with the advertised digest enters the content store.
actor DeviceUpload {
  private var file: URL?
  private var digest = ""
  private var size: Int64 = 0
  private var received: Int64 = 0

  deinit {
    if let file { try? FileManager.default.removeItem(at: file) }
  }

  func receive(_ part: PutContentPart, in library: Library) async throws {
    guard (0...PutContentPart.maximumSize).contains(part.size),
          (0...part.size).contains(part.offset), part.data.count <= PutContentPart.partSize,
          !part.data.isEmpty || part.size == 0, part.offset + Int64(part.data.count) <= part.size else {
      throw ProtocolError(.badRequest, "Invalid file size or offset.")
    }
    if part.offset == 0 {
      if let file { try? FileManager.default.removeItem(at: file) }
      file = try library.incomingFile()
      digest = part.digest
      size = part.size
      received = 0
    }
    guard let file, digest == part.digest, size == part.size, received == part.offset else {
      throw ProtocolError(.badRequest, "File parts arrived out of order.")
    }
    if received == 0 {
      try part.data.write(to: file)
    } else {
      let handle = try FileHandle(forWritingTo: file)
      defer { try? handle.close() }
      try handle.seek(toOffset: UInt64(received))
      try handle.write(contentsOf: part.data)
    }
    received += Int64(part.data.count)
    guard received == size else { return }
    self.file = nil
    defer { try? FileManager.default.removeItem(at: file) }
    guard try Library.digest(ofFile: file) == digest else {
      throw ProtocolError(.badRequest, "The file did not match its digest.")
    }
    try await library.storeContent(movingFile: file)
  }
}
