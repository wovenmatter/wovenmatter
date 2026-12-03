#if os(macOS)
import AppKit
#else
import UIKit
#endif
import Foundation
import Observation
import UniformTypeIdentifiers
import WovenProtocol

/// The links, images and files exchanged in chats, as the Library page lists them.
@MainActor
@Observable
final class LibraryItemsStore {
    /// The Library page's filters, search and order, kept while the app runs.
    var query = LibraryQuery()
    /// The items that match the last query.
    private(set) var items: [WorkspaceLibraryItem] = []
    /// Every place, folder and runtime with items, for the filters.
    private(set) var places: [LibraryPlace] = []
    private(set) var folders: [LibraryFolder] = []
    private(set) var runtimes: [RuntimeKind] = []
    /// The page shown, from 0, and whether another follows it.
    var page = 0
    private(set) var hasNextPage = false
    private(set) var loading = false
    /// Read once, so the empty page can say whether there is anything at all.
    private(set) var loaded = false
    /// Changes whenever chats change, so a shown Library reads again.
    private(set) var revision = 0
    /// Distinct images, newest first, for adding one to a Page.
    private(set) var images: [WorkspaceLibraryItem] = []
    /// Items whose file is being fetched to this Mac.
    private(set) var preparing: Set<String> = []
    /// The last command that failed, until dismissed.
    private(set) var error: String?
    /// Why the list could not be read.
    private(set) var loadError: String?

    @ObservationIgnored private weak var server: ServerConnection?
    @ObservationIgnored private weak var machines: MachinesStore?
    @ObservationIgnored private weak var settings: SettingsStore?
    @ObservationIgnored private var generation = 0

    init() {}

    func attach(_ server: ServerConnection, machines: MachinesStore, settings: SettingsStore) {
        self.server = server
        self.machines = machines
        self.settings = settings
    }

    /// Chats or folders changed in the library.
    func libraryChanged() { revision += 1 }

    /// Items on one page, so a long history is read and drawn a page at a time.
    static let pageSize = 25

    /// Reads the page `page` of the items matching `query`.
    func load(query: LibraryQuery) async {
        generation += 1
        let current = generation
        guard let server, server.isConnected else {
            loadError = ClientError.notConnected.localizedDescription
            return
        }
        loading = true
        defer { if current == generation { loading = false } }
        let request = ListLibraryItems(
            fromPerson: query.sender.map { $0 == .me },
            places: query.places.isEmpty ? nil : Array(query.places),
            runtimes: query.runtimes.isEmpty ? nil : Array(query.runtimes),
            kinds: query.kinds.isEmpty ? nil : Array(query.kinds),
            since: query.dateRange.start(),
            search: query.search, oldestFirst: query.oldestFirst,
            offset: page * Self.pageSize, limit: Self.pageSize)
        do {
            let read = try await server.call(request)
            guard current == generation else { return }
            // A page emptied by deletions gives way to the one before it.
            if read.items.isEmpty, page > 0 {
                page -= 1
                return
            }
            folders = read.folders
            items = read.items.map(workspaceItem)
            hasNextPage = read.more
            places = read.places
            runtimes = read.runtimes
            loaded = true
            loadError = nil
        } catch {
            guard current == generation else { return }
            loadError = DatabasesStore.message(error)
        }
    }

    /// Reads the distinct images sent in chats.
    func loadImages() async {
        guard let server, server.isConnected else { return }
        do {
            let page = try await server.call(ListLibraryItems(kinds: [.image], limit: 500))
            folders = page.folders
            var seen = Set<String>()
            images = page.items.filter { seen.insert($0.attachment?.digest ?? $0.id).inserted }.map(workspaceItem)
        } catch {
            self.error = DatabasesStore.message(error)
        }
    }

    /// Opens a link in the browser, or an image or file in the preview.
    func open(_ item: WorkspaceLibraryItem, onOpenFile: @escaping @MainActor (URL, String?) -> Void) {
        if let url = item.webURL {
            #if os(macOS)
            NSWorkspace.shared.open(url)
            #else
            UIApplication.shared.open(url)
            #endif
            return
        }
        Task {
            guard let file = await file(for: item) else { return }
            onOpenFile(file, "library:" + item.id)
        }
    }

    #if os(macOS)
    /// Saves a copy of an image or file where the person chooses, Downloads first.
    func download(_ item: WorkspaceLibraryItem) {
        Task {
            guard let file = await file(for: item) else { return }
            let panel = NSSavePanel()
            panel.title = "Download"
            panel.nameFieldStringValue = file.lastPathComponent
            panel.canCreateDirectories = true
            panel.directoryURL = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
            if let type = UTType(filenameExtension: file.pathExtension) { panel.allowedContentTypes = [type] }
            let result = await withCheckedContinuation { continuation in
                panel.begin { continuation.resume(returning: $0) }
            }
            guard result == .OK, let destination = panel.url else { return }
            do {
                if FileManager.default.fileExists(atPath: destination.path) {
                    try FileManager.default.removeItem(at: destination)
                }
                try FileManager.default.copyItem(at: file, to: destination)
            } catch {
                self.error = error.localizedDescription
            }
        }
    }
    #endif

    /// A local copy of an image's or file's content, fetched through this Mac's
    /// server (which fetches it from another machine when it lacks it), or nil
    /// with `error` set.
    func file(for item: WorkspaceLibraryItem) async -> URL? {
        guard let attachment = item.attachment else { return nil }
        preparing.insert(item.id)
        defer { preparing.remove(item.id) }
        do {
            return try await ContentFiles.file(digest: attachment.digest, name: attachment.name, server: server)
        } catch {
            self.error = DatabasesStore.message(error)
            return nil
        }
    }

    func dismissError() {
        error = nil
        loadError = nil
    }

    /// The message an item was sent in, for a chat that is no longer listed.
    func sourceMessage(_ item: WorkspaceLibraryItem) async throws -> String {
        guard let server, server.isConnected else { throw ClientError.notConnected }
        guard let message = try await server.call(SessionItems(sessionID: item.conversationID, ids: [item.messageID])).first else {
            throw LibraryFailure(message: "That message is no longer in its chat.")
        }
        switch message.content {
        case .userMessage(let text, _), .assistantMessage(let text, _): return text
        default: throw LibraryFailure(message: "That message has no text.")
        }
    }

    /// A local copy of a message attachment, fetched by its content digest.
    func attachmentURL(contentHash: String, fileName: String, mimeType: String,
                       remoteConversationID: String? = nil) async throws -> URL {
        try await ContentFiles.file(digest: contentHash, name: fileName, server: server)
    }

    // MARK: Names

    /// The workspace a machine's chats are listed under in the sidebar.
    func workspaceName(_ machineID: String) -> String {
        if let machine = machines?.machine(id: machineID) {
            return settings?.sidebarName(of: machine) ?? machine.name
        }
        return "Removed machine"
    }

    func folderName(_ place: LibraryPlace) -> String {
        guard let folderID = place.folderID else { return place.machineID.map(workspaceName) ?? "Bots" }
        if folderID.isEmpty { return "No folder" }
        return folders.first { $0.id == folderID }?.name ?? "Folder"
    }

    private func workspaceItem(_ item: WovenProtocol.LibraryItem) -> WorkspaceLibraryItem {
        let place: String
        if item.runtime == .bots {
            place = item.bot?.kind == .forum || item.bot?.kind == .forumThread ? "The Forum" : "Bots"
        } else {
            let folder = item.folderID.flatMap { id in folders.first { $0.id == id }?.name }
            place = [workspaceName(item.machineID), folder].compactMap { $0 }.joined(separator: " › ")
        }
        return WorkspaceLibraryItem(item: item, placeName: place)
    }
}

/// Files from the content store, fetched in pieces from this Mac's server
/// (which fetches what it lacks from another machine) into a temporary folder.
@MainActor
enum ContentFiles {
    static func file(digest: String, name: String, server: ServerConnection?) async throws -> URL {
        guard let server, server.isConnected else { throw ClientError.notConnected }
        let fileManager = FileManager.default
        let folder = fileManager.temporaryDirectory
            .appending(path: "Woven Content", directoryHint: .isDirectory)
            .appending(path: safe(digest), directoryHint: .isDirectory)
        let base = safe(name)
        let url = folder.appending(path: base.isEmpty ? "file" : base)
        if fileManager.fileExists(atPath: url.path) { return url }
        try fileManager.createDirectory(at: folder, withIntermediateDirectories: true)
        let partial = folder.appending(path: ".\(UUID().uuidString)")
        guard fileManager.createFile(atPath: partial.path, contents: nil) else {
            throw LibraryFailure(message: "The file could not be saved on this Mac.")
        }
        do {
            let handle = try FileHandle(forWritingTo: partial)
            defer { try? handle.close() }
            var offset: Int64 = 0
            while true {
                let chunk = try await server.call(FetchContent(digest: digest, offset: offset))
                try handle.write(contentsOf: chunk.data)
                offset += Int64(chunk.data.count)
                if offset >= chunk.size { break }
                if chunk.data.isEmpty { throw LibraryFailure(message: "The file ended early.") }
            }
            try handle.close()
            if fileManager.fileExists(atPath: url.path) {
                try? fileManager.removeItem(at: partial)
            } else {
                try fileManager.moveItem(at: partial, to: url)
            }
            return url
        } catch {
            try? fileManager.removeItem(at: partial)
            throw error
        }
    }

    /// Keeps bytes this Mac just stored (an image attached in a composer)
    /// where `file` would fetch them to, and returns that file.
    static func keep(_ data: Data, digest: String, name: String) throws -> URL {
        let folder = FileManager.default.temporaryDirectory
            .appending(path: "Woven Content", directoryHint: .isDirectory)
            .appending(path: safe(digest), directoryHint: .isDirectory)
        let base = safe(name)
        let url = folder.appending(path: base.isEmpty ? "file" : base)
        if FileManager.default.fileExists(atPath: url.path) { return url }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try data.write(to: url, options: .atomic)
        return url
    }

    private static func safe(_ component: String) -> String {
        String(component.map { "/:\0".contains($0) ? "_" : $0 }).trimmingCharacters(in: CharacterSet(charactersIn: ". "))
    }
}
