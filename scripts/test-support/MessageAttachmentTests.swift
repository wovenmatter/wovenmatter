import Foundation
import WovenProtocol

/// What a chat's and a channel's composer queue for one message.
@main
struct MessageAttachmentTests {
    static func main() throws {
        func file(_ hash: String, megabytes: Int64 = 1) -> AgentMessageAttachmentDraft {
            .file(AgentFileAttachmentDraft(kind: .file, fileName: "\(hash).pdf", mimeType: "application/pdf",
                                           sizeBytes: megabytes << 20, contentHash: hash, localURL: URL(filePath: "/\(hash).pdf")))
        }
        func refusal(_ queued: inout [AgentMessageAttachmentDraft], _ added: AgentMessageAttachmentDraft) -> AgentMessageAttachmentError? {
            do { try queued.attach(added); return nil } catch { return error as? AgentMessageAttachmentError }
        }
        // One file once, and eight at most. A note counts as neither.
        var queued: [AgentMessageAttachmentDraft] = []
        try queued.attach(.reference(AgentMessageReferenceDraft(kind: .note, resourceID: "n", titleSnapshot: "Note")))
        for name in ["a", "a", "b", "c", "d", "e", "f", "g", "h"] { try queued.attach(file(name)) }
        precondition(queued.count == 9 && queued.files.map(\.contentHash) == ["a", "b", "c", "d", "e", "f", "g", "h"])
        precondition(refusal(&queued, file("i")) == .tooManyFiles(maximum: 8) && queued.count == 9)
        // 50 MB together at most; one refused leaves the rest.
        queued = []
        for name in ["a", "b"] { try queued.attach(file(name, megabytes: 25)) }
        precondition(refusal(&queued, file("c")) == .totalTooLarge(maximumBytes: 50 << 20) && queued.count == 2)
        print("Message attachment checks passed")
    }
}
