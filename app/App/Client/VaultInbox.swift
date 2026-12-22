import Foundation
import UniformTypeIdentifiers
import WovenProtocol

/// Read a provider's temporary file before its completion handler returns.
/// The original bytes stay intact. Only a copy sent to chat is resized.
struct VaultFile: Sendable {
    let id: UUID
    let savedAt: Date
    let name: String
    let data: Data

    var mimeType: String {
        UTType(filenameExtension: (name as NSString).pathExtension)?.preferredMIMEType ?? "application/octet-stream"
    }

    struct Failure: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    init(reading url: URL, suggestedName: String? = nil, type: UTType? = nil,
         id: UUID = UUID(), savedAt: Date = Date()) throws {
        guard url.isFileURL else { throw CocoaError(.fileReadUnsupportedScheme) }
        let accessed = url.startAccessingSecurityScopedResource()
        defer { if accessed { url.stopAccessingSecurityScopedResource() } }
        let values = try url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
        guard values.isRegularFile == true else {
            throw Failure(message: "Choose individual files. To save a folder, compress it first.")
        }
        var name = suggestedName.flatMap { $0.isEmpty ? nil : ($0 as NSString).lastPathComponent } ?? url.lastPathComponent
        if let type, let ext = type.preferredFilenameExtension,
           UTType(filenameExtension: (name as NSString).pathExtension)?.conforms(to: type) != true {
            name += "." + ext
        }
        name = String(name.map { "/\\\0".contains($0) || $0.isNewline ? "_" : $0 })
        guard !name.isEmpty, name != ".", name != "..", name.utf8.count <= 255 else {
            throw Failure(message: "Use a shorter file name.")
        }
        let tooLarge = Failure(message: "\(name) is too large. Vault accepts files up to 25 MiB each.")
        guard (values.fileSize ?? 0) <= SaveToVault.maximumFileBytes else { throw tooLarge }
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let data = try handle.read(upToCount: SaveToVault.maximumFileBytes + 1) ?? Data()
        guard data.count <= SaveToVault.maximumFileBytes else { throw tooLarge }
        if let size = values.fileSize, data.count != size { throw CocoaError(.fileReadCorruptFile) }
        self.data = data
        self.name = name
        self.id = id
        self.savedAt = savedAt
    }
}

enum VaultCapture: Sendable {
    case link(SaveToVault)
    case file(VaultFile)

    @MainActor
    static func isFile(_ provider: NSItemProvider) -> Bool {
        if provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) { return true }
        if provider.canLoadObject(ofClass: NSURL.self) { return false }
        return provider.registeredContentTypes.contains {
            $0.conforms(to: .image) || $0.conforms(to: .movie) || $0.conforms(to: .audio) ||
                ($0.conforms(to: .data) && provider.suggestedName != nil)
        }
    }

    /// Request every representation while the drop is active. For a batch
    /// from Finder, keep just the URLs until each file is ready to upload.
    @MainActor
    static func beginLoading(_ provider: NSItemProvider) -> @MainActor () async throws -> Self {
        if provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
            let pending = Task.immediate { try await fileURL(provider) }
            return { .file(try await read(pending.value)) }
        }
        let pending = Task.immediate { try await loadItem(provider) }
        return { try await pending.value }
    }

    @MainActor
    private static func fileURL(_ provider: NSItemProvider) async throws -> URL {
        // Finder supplies a file URL. Never interpret a path or file: URL
        // supplied as text as permission to read a local file.
        try await withCheckedThrowingContinuation { continuation in
            provider.loadDataRepresentation(forTypeIdentifier: UTType.fileURL.identifier) { data, _ in
                guard let data, let url = URL(dataRepresentation: data, relativeTo: nil), url.isFileURL else {
                    continuation.resume(throwing: CocoaError(.fileReadCorruptFile))
                    return
                }
                continuation.resume(returning: url)
            }
        }
    }

    @MainActor
    private static func loadItem(_ provider: NSItemProvider) async throws -> Self {
        if provider.canLoadObject(ofClass: NSURL.self) {
            let url: URL? = await withCheckedContinuation { continuation in
                provider.loadObject(ofClass: NSURL.self) { value, _ in continuation.resume(returning: value as? URL) }
            }
            if let url, let link = VaultInbox.capture(address: url.absoluteString, title: provider.suggestedName, text: "") {
                return .link(link)
            }
        }
        let types = provider.registeredContentTypes
        if !isFile(provider), provider.canLoadObject(ofClass: NSString.self) {
            let text: String? = await withCheckedContinuation { continuation in
                provider.loadObject(ofClass: NSString.self) { value, _ in continuation.resume(returning: value as? String) }
            }
            if let text, let link = VaultInbox.capture(text: text) { return .link(link) }
        }
        // Photos, screenshots and drags from other apps may have no file URL.
        guard let type = types.first(where: {
            $0.conforms(to: .data) && !$0.conforms(to: .url) && (!$0.conforms(to: .plainText) || provider.suggestedName != nil)
        }) else {
            throw VaultFile.Failure(message: "Drop a file, an image or a web link.")
        }
        let name = provider.suggestedName ?? (type.conforms(to: .image) ? "Image" : nil)
        let file: VaultFile = try await withCheckedThrowingContinuation { continuation in
            provider.loadFileRepresentation(forTypeIdentifier: type.identifier) { url, error in
                guard let url else {
                    continuation.resume(throwing: error ?? CocoaError(.fileReadUnknown))
                    return
                }
                continuation.resume(with: Result { try VaultFile(reading: url, suggestedName: name, type: type) })
            }
        }
        return .file(file)
    }

    static func read(_ url: URL) async throws -> VaultFile {
        try await Task.detached { try VaultFile(reading: url) }.value
    }
}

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

    /// Keep bytes out of JSON and publish the directory in one rename.
    func enqueue(_ file: VaultFile) throws {
        let staging = folder.appending(path: "." + file.id.uuidString, directoryHint: .isDirectory)
        let destination = folder.appending(path: file.id.uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: staging) }
        try file.data.write(to: staging.appending(path: file.name))
        try FileManager.default.moveItem(at: staging, to: destination)
    }

    /// Leave a failed delivery where it is and continue with other
    /// shares. A retry carries the very same id back to the server.
    @MainActor
    func deliver(_ save: (VaultCapture) async throws -> Void) async throws {
        let files = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil,
                                                                 options: .skipsHiddenFiles)
        var failure: Error?
        for file in files {
            do {
                if file.pathExtension == "json" {
                    let link = try JSONDecoder().decode(SaveToVault.self, from: Data(contentsOf: file))
                    try await save(.link(link))
                } else if let id = UUID(uuidString: file.lastPathComponent) {
                    let attachment = try await Task.detached {
                        let contents = try FileManager.default.contentsOfDirectory(at: file, includingPropertiesForKeys: [.creationDateKey])
                        guard let url = contents.first, contents.count == 1 else { throw CocoaError(.fileReadCorruptFile) }
                        let date = try url.resourceValues(forKeys: [.creationDateKey]).creationDate ?? Date()
                        return try VaultFile(reading: url, id: id, savedAt: date)
                    }.value
                    try await save(.file(attachment))
                } else { continue }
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
