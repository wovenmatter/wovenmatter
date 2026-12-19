import Foundation
import Observation
import WovenProtocol

struct ChannelConversationKey: Hashable, Sendable {
    /// The channel's machine when the chat was opened.
    let machineID: String
    let channelID: String
    /// nil is the channel's main chat.
    let conversationID: Int?
}

/// One open channel conversation: its history, the reply being written, and messages not yet
/// recorded. While a pane shows it, it follows one `SubscribeChannels(open:)` on the server of the
/// channel's machine; while that machine is away it shows the conversation's saved items.
@MainActor
@Observable
final class ChannelChatStore {
    let key: ChannelConversationKey
    private(set) var state = ChannelConversationState()
    /// A thread's starting message.
    private(set) var origin: ChannelDisplayEntry?
    private(set) var viewedID: Int?
    private(set) var mainID: Int?
    private(set) var loading = true
    private(set) var sending = false
    private(set) var stopping = false
    var error: String?

    /// Reading the library's copy, which holds older items than those shown.
    private(set) var hasEarlierSaved = false

    /// Subscribed to the runtime's conversation, not reading the library's copy.
    private var isLive = false
    /// The library's copy is read a page at a time, newest first, as chats are.
    static let savedPage = 200
    @ObservationIgnored private var savedSessionID: String?
    @ObservationIgnored private var oldestSaved: Int?
    @ObservationIgnored private var savedToolEntry: String?
    @ObservationIgnored private weak var channels: ChannelsStore?
    @ObservationIgnored private var viewers = 0
    @ObservationIgnored private var following: Task<Void, Never>?
    @ObservationIgnored private var nextPendingID = 0

    init(key: ChannelConversationKey, channels: ChannelsStore) {
        self.key = key
        self.channels = channels
    }

    var isThread: Bool { viewedID != nil && mainID != nil && viewedID != mainID }

    /// Ready to take a message: subscribed, loaded, and showing the conversation asked for.
    var isReady: Bool {
        guard isLive, channels?.isLive(key.channelID) == true, !loading, let viewedID else { return false }
        return key.conversationID.map { $0 == viewedID } ?? (viewedID == mainID)
    }

    /// In a thread, only what was said in the thread. Inherited history stays with its parent.
    /// The id a message shows under here: the runtime's entry while it is
    /// followed, the saved item's place while the library's copy is read.
    func shownID(of target: ChannelMessageTarget) -> Int? { isLive ? target.entry : target.sequence }

    var visibleEntries: [ChannelDisplayEntry] {
        isThread ? state.entries.filter { $0.conversationId == viewedID } : state.entries
    }

    var turns: [ChannelTurn] {
        ChannelTurn.rows(visibleEntries, running: state.running, streaming: state.streaming, startedAt: state.startedAt)
    }

    func attach() {
        viewers += 1
        if viewers == 1 { open() }
    }

    func detach() {
        viewers = max(0, viewers - 1)
        if viewers == 0 { close() }
    }

    /// The runtime came or went: follow it, or read the library's copy.
    func reopen() {
        if viewers > 0 { open() }
    }

    private func open() {
        close()
        loading = true
        guard let channels else { return }
        // The library's copy needs no server of the channel's machine: on a device there is none while it is away.
        if channels.isLive(key.channelID), let server = channels.server(for: key.channelID) {
            var request: [String: JSONValue] = ["type": .string("conversation.open"), "channelId": .string(key.channelID)]
            if let conversationID = key.conversationID { request["conversationId"] = .integer(Int64(conversationID)) }
            following = Task { [weak self] in
                await server.follow(SubscribeChannels(open: .object(request)), reply: { [weak self] opened in
                    self?.opened(opened)
                }, event: { [weak self] event in
                    self?.receive(event)
                }, failure: { [weak self] failure in
                    self?.error = failure.message
                    self?.loading = false
                })
            }
        } else if channels.isReadingSaved(key.channelID) {
            following = Task { [weak self] in await self?.loadSaved() }
        }
    }

    private func close() {
        following?.cancel()
        following = nil
        isLive = false
        hasEarlierSaved = false
        savedSessionID = nil
        savedToolEntry = nil
    }

    private func opened(_ reply: ChannelsOpened) {
        channels?.apply(reply.status)
        guard let value = reply.opened else { return }
        do {
            let snapshot = try value.decode(ChannelsWire.ConversationSnapshot.self)
            origin = snapshot.threadOrigin.map(ChannelDisplayEntry.init)
            viewedID = snapshot.conversationId
            mainID = snapshot.mainConversationId
            state = ChannelConversationState(snapshot: snapshot, pending: state.pending)
            isLive = true
            loading = false
            error = nil
            let channelID = key.channelID
            Task { [weak channels] in await channels?.loadThreads(channelID: channelID) }
        } catch {
            self.error = error.localizedDescription
            loading = false
        }
    }

    private func receive(_ event: ChannelsEvent) {
        switch event {
        case .status(let status): channels?.apply(status)
        case .message(let value):
            guard case .event(let channelID, let conversationID, let event)? = try? value.decode(ChannelsWire.Message.self),
                  channelID == key.channelID, conversationID == viewedID else { return }
            state.apply(event)
            switch event {
            case .error(let message): error = message
            // A retry that got through: its notice has nothing left to say.
            case .entry(let entry) where entry.role == "assistant": error = nil
            default: break
            }
            if case .run(started: false) = event {
                // Thread titles may have been generated meanwhile.
                Task { [weak channels] in await channels?.loadThreads(channelID: channelID) }
            }
        }
    }

    /// The conversation as the library holds it; sending stays off.
    private func loadSaved() async {
        guard let channels, let server = channels.library else { return }
        let main = channels.savedChat(channelID: key.channelID, conversationID: nil)
        mainID = main?.conversationID
        origin = nil
        guard let chat = channels.savedChat(channelID: key.channelID, conversationID: key.conversationID) else {
            viewedID = key.conversationID ?? mainID
            state = ChannelConversationState()
            loading = false
            return
        }
        do {
            let items = try await server.call(SessionItems(sessionID: chat.session.id, beforeSequence: .max, limit: Self.savedPage))
            guard !Task.isCancelled else { return }
            viewedID = chat.conversationID
            state = ChannelConversationState()
            state.entries = ChannelDisplayEntry.saved(items, conversationID: chat.conversationID, continuing: &savedToolEntry)
            savedSessionID = chat.session.id
            oldestSaved = items.first?.sequence
            hasEarlierSaved = (items.first?.sequence ?? 1) > 1
            error = nil
        } catch {
            self.error = error.localizedDescription
        }
        loading = false
    }

    /// Pages in older items of the library's copy.
    func loadEarlierSaved() async {
        guard !isLive, hasEarlierSaved, let sessionID = savedSessionID, let oldest = oldestSaved, let viewedID,
              let server = channels?.library else { return }
        do {
            let items = try await server.call(SessionItems(sessionID: sessionID, beforeSequence: oldest, limit: Self.savedPage))
            guard savedSessionID == sessionID else { return }
            state.entries = ChannelDisplayEntry.saved(items, conversationID: viewedID, continuing: &savedToolEntry) + state.entries
            oldestSaved = items.first?.sequence ?? oldest
            hasEarlierSaved = (items.first?.sequence ?? 1) > 1
        } catch {
            self.error = error.localizedDescription
        }
    }

    /// Reports whether the server took the message, so the composer keeps it otherwise.
    func send(text: String, images: [Attachment] = [], context: String?) async -> Bool {
        guard isReady, let viewedID, let channels else { return false }
        if text.count > ChannelAttachmentDraft.maxMessageCharacters {
            error = "Message and attachments must total fewer than 100,000 characters."
            return false
        }
        sending = true
        defer { sending = false }
        error = nil
        nextPendingID += 1
        let pendingID = nextPendingID
        state.pending.append(.init(id: pendingID, text: text))
        var fields: [String: JSONValue] = ["channelId": .string(key.channelID), "conversationId": .integer(Int64(viewedID)),
                                           "text": .string(text)]
        if !images.isEmpty { fields["attachments"] = try? JSONValue(encoding: images) }
        if let context, !context.isEmpty { fields["context"] = .string(context) }
        if let machine = channels.thisMachineID { fields["fromMachine"] = .string(machine) }
        do {
            _ = try await channels.call("message.send", fields)
            return true
        } catch {
            state.pending.removeAll { $0.id == pendingID }
            self.error = error.localizedDescription
            return false
        }
    }

    func stop() async {
        guard !stopping, let viewedID, let channels else { return }
        stopping = true
        defer { stopping = false }
        error = nil
        do {
            _ = try await channels.call("conversation.abort", ["channelId": .string(key.channelID), "conversationId": .integer(Int64(viewedID))])
            // Queued follow-ups went with the reply: they never become entries.
            state.pending = []
        } catch {
            self.error = error.localizedDescription
        }
    }

    func startThread(from entry: ChannelDisplayEntry) async -> ChannelThread? {
        guard let viewedID, let channels else { return nil }
        error = nil
        do {
            let result = try await channels.call("thread.fork", ["channelId": .string(key.channelID), "conversationId": .integer(Int64(viewedID)),
                                                             "entryId": .integer(Int64(entry.id))], as: ChannelsWire.ThreadResult.self)
            await channels.loadThreads(channelID: key.channelID)
            return ChannelThread(result.thread)
        } catch {
            self.error = error.localizedDescription
            return nil
        }
    }
}

/// Text and attachments not sent yet, keyed by channel and conversation.
@MainActor
@Observable
final class ChannelDraftStore {
    struct Draft: Equatable {
        var text = ""
        var attachments: [ChannelAttachmentDraft] = []
        /// Images, already in the channel's machine's content store.
        var images: [AgentFileAttachmentDraft] = []

        /// Adds what was staged, each image once; refuses images past what one message takes.
        mutating func add(text: [ChannelAttachmentDraft], images added: [AgentFileAttachmentDraft]) throws {
            let new = added.filter { image in !images.contains { $0.contentHash == image.contentHash } }
            guard images.count + new.count <= AgentMessageAttachmentLimits.maximumCount else {
                throw AgentMessageAttachmentError.tooManyFiles(maximum: AgentMessageAttachmentLimits.maximumCount)
            }
            attachments += text
            images += new
        }
    }
    private var drafts: [ChannelConversationKey: Draft] = [:]

    subscript(key: ChannelConversationKey) -> Draft {
        get { drafts[key] ?? Draft() }
        set { drafts[key] = newValue == Draft() ? nil : newValue }
    }
}
