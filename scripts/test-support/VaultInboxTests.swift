import AppKit
import UniformTypeIdentifiers
import WovenProtocol

/// No app group or network needed. Exercise both ways a share arrives
/// and a restart between the extension writing and the app importing.
@main
struct VaultInboxTests {
    @MainActor
    static func main() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let inbox = try VaultInbox(container: root)
        let address = "https://x.com/reader/status/123?s=20"
        let text = NSExtensionItem()
        text.attachments = [NSItemProvider(object: "A post to discuss\n\(address)" as NSString)]
        let url = NSExtensionItem()
        url.attachments = [NSItemProvider(object: URL(string: "https://youtu.be/watch")! as NSURL)]
        url.attributedTitle = NSAttributedString(string: "Watch later")
        url.attributedContentText = NSAttributedString(string: "Trailer")
        guard case .link(let post) = try await ShareViewController.capture([text]),
              case .link(let video) = try await ShareViewController.capture([url]) else {
            fatalError("Missing link")
        }
        precondition(post.url == address && post.note == "A post to discuss")
        precondition(video.url == "https://youtu.be/watch" && video.title == "Watch later" && video.note == "Trailer")
        precondition(VaultInbox.capture(text: "No link here") == nil)
        precondition(VaultInbox.capture(text: "file:///tmp/file") == nil)
        precondition(VaultInbox.capture(text: "https://user@swift.org") == nil)
        try inbox.enqueue(post)
        try inbox.enqueue(video)
        var delivered: [UUID] = []
        do {
            try await VaultInbox(container: root).deliver { capture in
                guard case .link(let request) = capture else { fatalError("Expected a link") }
                if request.id == post.id { throw CocoaError(.fileReadUnknown) }
                delivered.append(request.id)
            }
            fatalError("The failed share must be reported")
        } catch CocoaError.fileReadUnknown {}
        precondition(delivered == [video.id])
        try await VaultInbox(container: root).deliver { capture in
            guard case .link(let request) = capture else { fatalError("Expected a link") }
            precondition(request.url == post.url && request.note == post.note && request.savedAt == post.savedAt)
            delivered.append(request.id)
        }
        precondition(delivered == [video.id, post.id])
        let png = Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+jRZkAAAAASUVORK5CYII=")!
        let source = root.appending(path: "Screenshot 10.03 AM.png")
        try png.write(to: source)
        let drops = [source, URL(string: address)!].map { VaultCapture.beginLoading(NSItemProvider(object: $0 as NSURL)) }
        guard case .file(let image) = try await drops[0](),
              case .link(let dropped) = try await drops[1]() else {
            fatalError("Expected a file and a link")
        }
        precondition(dropped.url == address)
        precondition(image.name == source.lastPathComponent && image.data == png && image.mimeType == "image/png")
        try inbox.enqueue(image)
        try FileManager.default.removeItem(at: source)
        do {
            try await inbox.deliver { _ in throw CocoaError(.fileReadUnknown) }
            fatalError("The failed file must stay queued")
        } catch CocoaError.fileReadUnknown {}
        try await VaultInbox(container: root).deliver { capture in
            guard case .file(let file) = capture else { fatalError("Expected a file") }
            precondition(file.data == png && file.id == image.id && file.name == image.name)
        }
        let picture = NSItemProvider()
        picture.registerDataRepresentation(for: .png, visibility: .all) { completion in
            completion(png, nil)
            return nil
        }
        let share = NSExtensionItem()
        share.attachments = [picture]
        guard case .file(let captured) = try await ShareViewController.capture([share]) else { fatalError("Expected image bytes") }
        precondition(captured.mimeType == "image/png" && captured.data == png)
        // The sender's original path isn't readable in the extension, but
        // the provider also offers a temporary file with the same bytes.
        let pdf = Data("%PDF-1.7\n".utf8)
        let inaccessible = root.appending(path: "Receipt.pdf")
        let provider = NSItemProvider()
        provider.registerDataRepresentation(for: .fileURL, visibility: .all) { completion in
            completion(inaccessible.dataRepresentation, nil)
            return nil
        }
        provider.registerDataRepresentation(for: .pdf, visibility: .all) { completion in
            completion(pdf, nil)
            return nil
        }
        share.attachments = [provider]
        guard case .file(let copy) = try await ShareViewController.capture([share]) else { fatalError("Expected a PDF") }
        precondition(copy.name == "Receipt.pdf" && copy.mimeType == "application/pdf" && copy.data == pdf)
        let textFile = root.appending(path: "Notes.txt")
        try Data(address.utf8).write(to: textFile)
        let document = VaultCapture.beginLoading(NSItemProvider(object: textFile as NSURL))
        guard case .file(let notes) = try await document() else {
            fatalError("A dropped document must not become a link")
        }
        precondition(notes.name == "Notes.txt" && notes.mimeType == "text/plain")
        do {
            _ = try VaultFile(reading: root)
            fatalError("A folder isn't a file")
        } catch is VaultFile.Failure {}
        let handle = try FileHandle(forWritingTo: textFile)
        try handle.truncate(atOffset: UInt64(SaveToVault.maximumFileBytes + 1))
        try handle.close()
        do {
            _ = try VaultFile(reading: textFile)
            fatalError("An oversized file should fail before upload")
        } catch is VaultFile.Failure {}
        try await inbox.deliver { _ in fatalError("Already delivered") }

        let staged = inbox.folder.appending(path: "." + UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: staged, withIntermediateDirectories: false)
        let corrupt = inbox.folder.appending(path: UUID().uuidString + ".json")
        try Data("incomplete".utf8).write(to: corrupt)
        try inbox.enqueue(video)
        var received = false
        do {
            try await inbox.deliver { _ in received = true }
            fatalError("An unreadable share should be reported")
        } catch let share as VaultInbox.Unreadable {
            precondition(share.id.lastPathComponent == corrupt.lastPathComponent)
            precondition(received)
            try inbox.discard(share)
        }
        precondition(!FileManager.default.fileExists(atPath: corrupt.path))
        precondition(FileManager.default.fileExists(atPath: staged.path))
        try await inbox.deliver(now: Date().addingTimeInterval(2 * 86400)) { _ in fatalError("Already delivered") }
        precondition(!FileManager.default.fileExists(atPath: staged.path))
    }
}
