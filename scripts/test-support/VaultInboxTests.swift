import AppKit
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
        guard let post = await ShareViewController.capture([text]),
              let video = await ShareViewController.capture([url]) else {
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
            try await VaultInbox(container: root).deliver { request in
                if request.id == post.id { throw CocoaError(.fileReadUnknown) }
                delivered.append(request.id)
            }
            fatalError("The failed share must be reported")
        } catch CocoaError.fileReadUnknown {}
        precondition(delivered == [video.id])
        try await VaultInbox(container: root).deliver { request in
            precondition(request.url == post.url && request.note == post.note && request.savedAt == post.savedAt)
            delivered.append(request.id)
        }
        precondition(delivered == [video.id, post.id])
        try await inbox.deliver { _ in fatalError("Already delivered") }
    }
}
