import Foundation
import WovenProtocol

/// The only data the share extension and app have in common. Each
/// delivery is published atomically. Only the app talks to the server.
struct VaultInbox: Sendable {
    let folder: URL

    init() throws {
        guard let group = Bundle.main.object(forInfoDictionaryKey: "VaultGroup") as? String,
              let container = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: group) else {
            throw CocoaError(.fileWriteNoPermission)
        }
        try self.init(container: container)
    }

    init(container: URL) throws {
        folder = container.appending(path: "Vault", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    func enqueue(_ link: SaveToVault) throws {
        let destination = folder.appending(path: link.id.uuidString + ".json")
        try JSONEncoder().encode(link).write(to: destination, options: .atomic)
    }

    /// Leave a failed delivery where it is and continue with other
    /// shares. A retry carries the very same id back to the server.
    @MainActor
    func deliver(_ save: (SaveToVault) async throws -> Void) async throws {
        let files = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil,
                                                                 options: .skipsHiddenFiles)
        var failure: Error?
        for file in files where file.pathExtension == "json" {
            do {
                let link = try JSONDecoder().decode(SaveToVault.self, from: Data(contentsOf: file))
                try await save(link)
                try FileManager.default.removeItem(at: file)
            } catch {
                failure = error
            }
        }
        if let failure { throw failure }
    }

    /// Some apps share plain text containing the link, others supply a
    /// separate title, description and URL. Prefer the explicit URL.
    static func capture(address: String? = nil, title: String? = nil, text: String) -> SaveToVault? {
        let body = String(text.prefix(32768)).trimmingCharacters(in: .whitespacesAndNewlines)
        let url: String
        var context = body
        if let address, VaultItem.webURL(address) != nil {
            url = address
            context = body.replacingOccurrences(of: address, with: "")
        } else if VaultItem.webURL(body) != nil {
            url = body
            context = ""
        } else {
            guard body.utf8.count <= 65536,
                  let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue),
                  let match = detector.firstMatch(in: body, range: NSRange(body.startIndex..., in: body)),
                  let range = Range(match.range, in: body) else { return nil }
            url = String(body[range])
            guard VaultItem.webURL(url) != nil else { return nil }
            context.removeSubrange(range)
        }
        let label = title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let note = context.trimmingCharacters(in: .whitespacesAndNewlines)
        // Bound metadata from other apps before writing a delivery.
        func bounded(_ value: String, bytes: Int) -> String {
            var result = String(decoding: value.utf8.prefix(bytes), as: UTF8.self).replacingOccurrences(of: "\0", with: "")
            while result.utf8.count > bytes { result.removeLast() }
            return result
        }
        return SaveToVault(url: url, title: label == url ? "" : bounded(label, bytes: 2048),
                           note: note == label ? "" : bounded(note, bytes: 16384))
    }
}
