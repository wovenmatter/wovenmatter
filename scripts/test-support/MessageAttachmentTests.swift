import Foundation
import WovenProtocol

/// What a chat's and a channel's composer queue for one message.
@main
struct MessageAttachmentTests {
    @MainActor
    static func main() async throws {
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

        // A channel's message: every note and chat is exported and checked before the caller has anything to send.
        func note(_ id: String) -> AgentMessageAttachmentDraft {
            .reference(AgentMessageReferenceDraft(kind: .note, resourceID: id, titleSnapshot: id))
        }
        func exported(_ drafts: [AgentMessageAttachmentDraft], bytes: [String: Int64]) async throws -> [Attachment] {
            try await drafts.exported { reference in
                (Data(reference.resourceID.utf8), Attachment(name: "\(reference.resourceID).md", mimeType: "text/markdown",
                                                             digest: reference.resourceID, size: bytes[reference.resourceID]!))
            }.map { draft, export in
                if case .file(let file) = draft { return file.attachment }
                return export!.attachment
            }
        }
        func refusal(_ drafts: [AgentMessageAttachmentDraft], bytes: [String: Int64]) async -> AgentMessageAttachmentError? {
            do { _ = try await exported(drafts, bytes: bytes); return nil } catch { return error as? AgentMessageAttachmentError }
        }
        let most = AgentMessageAttachmentLimits.maximumFileBytes
        let kept = try await exported([note("n"), file("a", megabytes: 25), note("m")], bytes: ["n": 1, "m": most - 1])
        precondition(kept.map(\.digest) == ["n", "a", "m"])
        let large = await refusal([file("a"), note("n"), note("m")], bytes: ["n": 1, "m": most + 1])
        precondition(large == .fileTooLarge(name: "m.md", maximumBytes: most))
        let together = await refusal([note("n"), note("m"), file("a", megabytes: 25)], bytes: ["n": most, "m": 1])
        precondition(together == .totalTooLarge(maximumBytes: AgentMessageAttachmentLimits.maximumTotalBytes))
        let many = await refusal((0..<9).map { note("\($0)") }, bytes: Dictionary(uniqueKeysWithValues: (0..<9).map { ("\($0)", 1) }))
        precondition(many == .tooManyFiles(maximum: 8))
        print("Message attachment checks passed")
    }
}
