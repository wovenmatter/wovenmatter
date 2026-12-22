import Foundation
import WovenProtocol

// Only the host app reads shared-container file dates and drains the inbox.
// The share extension just publishes a completed delivery.
extension VaultInbox {
    struct Unreadable: LocalizedError, Identifiable {
        fileprivate let file: URL
        let reason: String
        var id: URL { file }
        var errorDescription: String? { reason }
    }

    /// Leave failures queued and keep importing the rest. Only an unreadable
    /// delivery can be discarded. A failed server call always remains retryable.
    @MainActor
    func deliver(now: Date = Date(), _ save: (VaultCapture) async throws -> Void) async throws {
        let files = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.creationDateKey])
        var failure: Error?
        for file in files {
            let name = file.lastPathComponent
            if name.hasPrefix(".") {
                // A terminated extension may leave an unpublished .<UUID>
                // directory. Never touch a new writer or another hidden file.
                if UUID(uuidString: String(name.dropFirst())) != nil,
                   let values = try? file.resourceValues(forKeys: [.creationDateKey, .isDirectoryKey, .isSymbolicLinkKey]),
                   values.isDirectory == true, values.isSymbolicLink != true,
                   let created = values.creationDate, now.timeIntervalSince(created) > 24 * 60 * 60 {
                    try? FileManager.default.removeItem(at: file)
                }
                continue
            }
            let link = file.pathExtension == "json"
            guard let id = UUID(uuidString: link ? file.deletingPathExtension().lastPathComponent : name) else { continue }
            let capture: VaultCapture
            do {
                capture = try await Task.detached {
                    if link {
                        let request = try JSONDecoder().decode(SaveToVault.self, from: Data(contentsOf: file))
                        guard request.id == id, request.attachment == nil, VaultItem.webURL(request.url) != nil else {
                            throw CocoaError(.fileReadCorruptFile)
                        }
                        return VaultCapture.link(request)
                    }
                    let contents = try FileManager.default.contentsOfDirectory(at: file, includingPropertiesForKeys: [.creationDateKey])
                    guard let url = contents.first, contents.count == 1 else { throw CocoaError(.fileReadCorruptFile) }
                    let date = try url.resourceValues(forKeys: [.creationDateKey]).creationDate ?? now
                    return .file(try VaultFile(reading: url, id: id, savedAt: date))
                }.value
            } catch {
                failure = Unreadable(file: file, reason: error.localizedDescription)
                continue
            }
            do {
                try await save(capture)
                try FileManager.default.removeItem(at: file)
            } catch {
                if failure == nil { failure = error }
            }
        }
        if let failure { throw failure }
    }

    func discard(_ share: Unreadable) throws {
        guard share.file.deletingLastPathComponent().resolvingSymlinksInPath().path == folder.resolvingSymlinksInPath().path else {
            throw CocoaError(.fileWriteNoPermission)
        }
        try FileManager.default.removeItem(at: share.file)
    }
}
