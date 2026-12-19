import Foundation
import Observation
import WovenProtocol

/// One SessionStore per open chat, created on demand, and kept for the
/// chats opened or about to be opened lately (`kept`), so opening one shows
/// it at once while its live view resumes.
@MainActor
@Observable
final class SessionsStore {
    /// Created while a view draws, so not itself observed; each store is.
    @ObservationIgnored private var stores: [String: SessionStore] = [:]
    @ObservationIgnored private weak var server: ServerConnection?
    @ObservationIgnored private weak var workspace: WorkspaceStore?
    @ObservationIgnored private weak var settings: SettingsStore?

    init() {}

    func attach(_ server: ServerConnection, workspace: WorkspaceStore, settings: SettingsStore) {
        self.server = server
        self.workspace = workspace
        self.settings = settings
        for store in stores.values { store.attach(server, workspace: workspace, settings: settings) }
    }

    /// The store for a chat, created the first time it is opened.
    func session(for sessionID: String) -> SessionStore {
        if let store = stores[sessionID] { return store }
        let store = SessionStore(sessionID: sessionID)
        if let workspace { store.attach(server, workspace: workspace, settings: settings) }
        stores[sessionID] = store
        return store
    }

    /// How many views follow each chat's live view now, and the one task that follows it for them.
    @ObservationIgnored private var followers: [String: Int] = [:]
    @ObservationIgnored private var following: [String: Task<Void, Never>] = [:]

    /// Follows a chat's live view until the task is cancelled. Views share one
    /// subscription per chat; when no view follows it any more, its store
    /// rests among those kept.
    func follow(_ sessionID: String) async {
        let store = session(for: sessionID)
        followers[sessionID, default: 0] += 1
        resting.removeAll { $0 == sessionID }
        // Started at once: the chat's live view is asked for before this
        // turn of the run loop goes on to make and lay out its panel.
        if following[sessionID] == nil { following[sessionID] = Task.immediate { await store.follow() } }
        while !Task.isCancelled { try? await Task.sleep(for: .seconds(3600)) }
        followers[sessionID, default: 1] -= 1
        if followers[sessionID] == 0 {
            followers[sessionID] = nil
            following.removeValue(forKey: sessionID)?.cancel()
            if stores[sessionID] === store { rest(sessionID) }
        }
    }

    /// The chat chosen last, followed from the moment it was chosen.
    @ObservationIgnored private var followingAhead: Task<Void, Never>?

    /// Follows a chat from the moment it is chosen, before a view of it is
    /// made: its live view is on its way while its panel is built, and the
    /// view that follows it takes over. Only the chat chosen last is followed
    /// ahead, and only for a moment.
    func followAhead(_ sessionID: String) {
        followingAhead?.cancel()
        let ahead = Task.immediate { await self.follow(sessionID) }
        followingAhead = ahead
        Task {
            try? await Task.sleep(for: .seconds(2))
            ahead.cancel()
        }
    }

    /// How many views show each chat, shown or kept hidden.
    @ObservationIgnored private var holders: [String: Int] = [:]

    /// Keeps a chat's store until the task is cancelled, without following
    /// its live view: a view kept hidden goes on showing the store it was
    /// made with, so that store must be the one its live view resumes in
    /// when it shows again.
    func hold(_ sessionID: String) async {
        let store = session(for: sessionID)
        holders[sessionID, default: 0] += 1
        while !Task.isCancelled { try? await Task.sleep(for: .seconds(3600)) }
        holders[sessionID, default: 1] -= 1
        if holders[sessionID] == 0 {
            holders[sessionID] = nil
            if followers[sessionID] == nil, stores[sessionID] === store { rest(sessionID) }
        }
    }

    /// How many chats no view follows keep their stores.
    static let kept = 24
    /// Those chats, the most recently left or read ahead last.
    @ObservationIgnored private var resting: [String] = []

    /// Keeps a chat's store among those resting, letting the oldest go past
    /// `kept`; one a view still shows rests again when no view does.
    private func rest(_ sessionID: String) {
        resting.removeAll { $0 == sessionID }
        resting.append(sessionID)
        while resting.count > Self.kept {
            let dropped = resting.removeFirst()
            if followers[dropped] == nil, holders[dropped] == nil { stores[dropped] = nil }
        }
    }

    /// Reads a chat's newest saved page ahead of its opening (the pointer
    /// rests on it in a list, or it is among the latest), so it shows the
    /// moment it is chosen. Only this Mac's library is asked: nothing is
    /// followed and nothing is marked read.
    func prefetch(_ sessionID: String) {
        let store = session(for: sessionID)
        guard !store.hasLoaded, followers[sessionID] == nil, !prefetching.contains(sessionID) else { return }
        prefetching.insert(sessionID)
        rest(sessionID)
        Task {
            await store.prefetch()
            prefetching.remove(sessionID)
        }
    }
    @ObservationIgnored private var prefetching: Set<String> = []

    /// Reads a chat ahead once the pointer has rested on its row a moment:
    /// one passing over is not. Cancelled when the pointer leaves.
    func readAheadAfterHover(_ sessionID: String) async {
        try? await Task.sleep(for: .milliseconds(60))
        guard !Task.isCancelled else { return }
        prefetch(sessionID)
    }

    /// The store of a chat that has been opened, if any.
    func conversationState(for sessionID: String) -> SessionStore? {
        stores[sessionID]
    }

    /// A move made elsewhere changes which server a visible chat follows.
    /// An Apple device supplies finished items by sync while it owns the chat.
    func synced(_ changed: Set<String>?) async {
        for id in Array(followers.keys) where changed?.contains(id) != false {
            guard let store = stores[id], let machine = workspace?.conversation(id: id)?.machineID else { continue }
            store.syncedOwner(machine)
            if workspace?.isRemoteDevice(machine) == true { await store.refresh() }
        }
    }

    // MARK: Used by shell

    /// Pi Durable answered with another model than the one chosen; the window shows it once.
    var defaultAgentFallbackNotice: String?

    /// Uploads files to be attached to a message and returns their composer chips.
    /// Each file goes into this Mac's server's content store; a turn to another
    /// machine's session puts it into that machine's store too (`SessionStore.send`).
    func stageMessageAttachments(_ urls: [URL]) async throws -> [AgentMessageAttachmentDraft] {
        var drafts: [AgentMessageAttachmentDraft] = []
        for url in urls {
            drafts.append(.file(try await MessageAttachmentStaging.stage(url, server: server)))
        }
        return drafts
    }
}
