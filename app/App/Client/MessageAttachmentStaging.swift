import Foundation
import UniformTypeIdentifiers
import WovenProtocol

/// Files attached in a composer, put into the content store of the server
/// that runs what they are sent to: a session's owner, or a channel's machine.
@MainActor
enum MessageAttachmentStaging {
    /// The largest image read to be made ready for models; it is sent far smaller.
    private static let maximumSourceImageBytes: Int64 = 200 * 1_024 * 1_024

    static func isImage(_ url: URL) -> Bool {
        UTType(filenameExtension: url.pathExtension)?.conforms(to: .image) == true
    }

    /// Stores one file and returns its composer chip. An image is first made
    /// one every model takes (`MessageImage`), and that copy is kept on this
    /// Mac with the content fetched for chats, so its chip shows it and a send
    /// to another machine still has it after a pasted original is gone.
    static func stage(_ url: URL, server: ServerConnection?) async throws -> AgentFileAttachmentDraft {
        guard let server, server.isConnected else { throw ClientError.notConnected }
        let name = url.lastPathComponent
        let size = Int64((try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0)
        let image = isImage(url)
        let limit = image ? maximumSourceImageBytes : AgentMessageAttachmentLimits.maximumFileBytes
        guard size <= limit else { throw AgentMessageAttachmentError.fileTooLarge(name: name, maximumBytes: limit) }
        let data: Data
        do { data = try await Task.detached { try Data(contentsOf: url) }.value } catch {
            throw AgentMessageAttachmentError.unreadableFile(name)
        }
        guard image else {
            let stored = try await server.call(PutContent(data: data))
            let mimeType = UTType(filenameExtension: url.pathExtension)?.preferredMIMEType ?? "application/octet-stream"
            return AgentFileAttachmentDraft(kind: .file, fileName: name, mimeType: mimeType, sizeBytes: stored.size,
                                            contentHash: stored.digest, localURL: url)
        }
        guard let prepared = await Task.detached(operation: { MessageImage.prepare(data, fileName: name) }).value else {
            throw AgentMessageAttachmentError.unreadableFile(name)
        }
        let stored = try await server.call(PutContent(data: prepared.data))
        let local = try ContentFiles.keep(prepared.data, digest: stored.digest, name: prepared.fileName)
        return AgentFileAttachmentDraft(kind: .image, fileName: prepared.fileName, mimeType: prepared.mimeType,
                                        sizeBytes: stored.size, contentHash: stored.digest, localURL: local)
    }
}

extension ChannelAttachmentDraft {
    /// Files dropped, pasted or chosen in a channel's composer:
    /// images go into the content store of the channel's machine, to reach the model as images;
    /// text files become message text.
    @MainActor
    static func stage(_ urls: [URL], server: ServerConnection?) async throws
        -> (text: [ChannelAttachmentDraft], images: [AgentFileAttachmentDraft]) {
        var text: [ChannelAttachmentDraft] = []
        var images: [AgentFileAttachmentDraft] = []
        for url in urls {
            if MessageAttachmentStaging.isImage(url) {
                images.append(try await MessageAttachmentStaging.stage(url, server: server))
            } else {
                text.append(try read(url))
            }
        }
        return (text, images)
    }
}
