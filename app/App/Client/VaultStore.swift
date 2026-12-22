import Foundation
import Observation
import WovenProtocol

/// Each window searches independently. All of them follow the same
/// library changes and the same inbox of shares.
@Observable @MainActor
final class VaultStore {
    var revision = 0
    private(set) var importError: String?
    private(set) var unreadableShare: VaultInbox.Unreadable?
    private(set) var importing = false
    @ObservationIgnored private weak var server: ServerConnection?
    @ObservationIgnored private var watch: (any DispatchSourceFileSystemObject)?
    @ObservationIgnored private var needsImport = false

    func attach(_ server: ServerConnection) {
        self.server = server
        guard let inbox = try? VaultInbox() else { return }
        let descriptor = open(inbox.folder.path, O_EVTONLY | O_CLOEXEC)
        guard descriptor >= 0 else { return }
        let changes = DispatchSource.makeFileSystemObjectSource(fileDescriptor: descriptor, eventMask: .write, queue: .main)
        changes.setCancelHandler { close(descriptor) }
        changes.setEventHandler { [weak self] in
            Task { @MainActor in self?.importShares() }
        }
        changes.activate()
        watch = changes
    }

    func call<R: Request>(_ request: R) async throws -> R.Reply {
        guard let server, server.isConnected else { throw ClientError.notConnected }
        return try await server.call(request)
    }

    func save(_ capture: VaultCapture) async throws {
        let request: SaveToVault
        switch capture {
        case .link(let link):
            request = link
        case .file(let file):
            let stored = try await call(PutContent(data: file.data))
            let attachment = Attachment(name: file.name, mimeType: file.mimeType, digest: stored.digest, size: stored.size)
            request = SaveToVault(attachment: attachment, id: file.id, savedAt: file.savedAt)
        }
        _ = try await call(request)
    }

    func file(_ attachment: Attachment) async throws -> URL {
        try await ContentFiles.file(digest: attachment.digest, name: attachment.name, server: server)
    }

    func draft(_ attachment: Attachment) async throws -> AgentMessageAttachmentDraft {
        let url = try await file(attachment)
        return .file(try await MessageAttachmentStaging.stage(url, server: server))
    }

    /// Drain on connection, on foreground and on directory changes.
    /// If a call failed keep its file for retry and continue with the rest.
    func importShares() {
        guard server?.isConnected == true else { return }
        if importing { needsImport = true; return }
        guard let inbox = try? VaultInbox() else { return }
        importing = true
        Task {
            defer { importing = false }
            repeat {
                needsImport = false
                do {
                    try await inbox.deliver { try await self.save($0) }
                    importError = nil
                    unreadableShare = nil
                } catch {
                    importError = DatabasesStore.message(error)
                    unreadableShare = error as? VaultInbox.Unreadable
                }
            } while needsImport
        }
    }

    func discard(_ share: VaultInbox.Unreadable) {
        guard !importing, unreadableShare?.id == share.id else { return }
        do {
            try VaultInbox().discard(share)
            unreadableShare = nil
            importError = nil
            importShares()
        } catch {
            importError = DatabasesStore.message(error)
        }
    }
}
