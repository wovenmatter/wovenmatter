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
    /// How often the person pressed Stop, so a message whose files are still on their way then is not sent.
    @ObservationIgnored private var stops = 0
    /// Ends the wait for a message's files. The one on its way goes on, and no other starts.
    @ObservationIgnored private var stopUpload: (() -> Void)?
    var error: String?

    /// The runtime and the library number their history differently.
    private enum Cursor {
        case live(before: Int)
        case saved(sessionID: String, before: Int)
    }
    private var earlier: Cursor?
    var hasEarlier: Bool { earlier != nil }
    @ObservationIgnored private var savedToolEntry: String?
    @ObservationIgnored private var paging: Task<Bool, Never>?

    /// Subscribed to the runtime's conversation, not reading the library's copy.
    private var isLive = false
    /// The library's copy is read a page at a time, newest first, as chats are.
    static let savedPage = 200
    @ObservationIgnored private(set) weak var channels: ChannelsStore?
    @ObservationIgnored private var viewers = 0
    @ObservationIgnored private var following: Task<Void, Never>?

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

    /// The id a message shows under here: the runtime's entry while it is
    /// followed, the saved item's place while the library's copy is read.
    func shownID(of target: ChannelMessageTarget) -> Int? { isLive ? target.entry : target.sequence }

    /// Only what was said in this thread. Inherited history stays with its parent.
    var visibleEntries: [ChannelDisplayEntry] {
        isThread ? state.entries.filter { $0.conversationId == viewedID } : state.entries
    }

    /// The running turn's checklist, for the composer's Tasks badge.
    var taskProgress: ConversationTaskProgress? {
        ConversationTaskProgress(runID: key.channelID, planID: "plan",
                                 entries: state.plan.map { AgentRunPlanEntry(content: $0.text, status: $0.status.rawValue) })
    }

    var turns: [ChannelTurn] {
        ChannelTurn.rows(visibleEntries, running: state.running, streaming: state.streaming, startedAt: state.startedAt, quiet: quietReports)
    }

    /// A Mac shows a started session's card, which stands for its reports, as in a chat.
    private var quietReports: Set<Int> {
        #if os(macOS)
        ChannelDisplayEntry.quietReports(visibleEntries, threadStarts: Set((channels?.threads(for: key.channelID) ?? []).compactMap(\.forkedAt)))
        #else
        []
        #endif
    }

    func attach() {
        viewers += 1
        if viewers == 1 { open() }
    }

    func detach() {
        viewers = max(0, viewers - 1)
        if viewers == 0 {
            close()
            // The window keeps this store for an instant reopen. Keep only
            // a recent page once the last reader has left the conversation.
            if state.entries.count > Self.savedPage {
                state.entries = Array(state.entries.suffix(Self.savedPage))
            }
        }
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
                }, stopOnNotFound: true, failure: { [weak self] failure in
                    guard let self else { return }
                    loading = false
                    if failure.code == .notFound, viewedID != nil {
                        // Its thread was deleted: nothing runs or comes, and no error shows until the list closes the page.
                        state.apply(.run(started: false))
                        state.pending.removeAll(where: \.isTaken)
                    } else {
                        error = failure.message
                    }
                    // A thread deleted while the app was closed: the channel's list tells.
                    let channelID = key.channelID
                    if key.conversationID != nil { Task { [weak channels = self.channels] in await channels?.loadThreads(channelID: channelID) } }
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
        resetHistory()
    }

    private func resetHistory() {
        paging?.cancel()
        paging = nil
        earlier = nil
        savedToolEntry = nil
    }

    private func opened(_ reply: ChannelsOpened) {
        channels?.apply(reply.status)
        guard let value = reply.opened else { return }
        do {
            let snapshot = try value.decode(ChannelsWire.ConversationSnapshot.self)
            resetHistory()
            earlier = snapshot.beforeEntryId.map { .live(before: $0) }
            origin = snapshot.threadOrigin.map(ChannelDisplayEntry.init)
            viewedID = snapshot.conversationId
            mainID = snapshot.mainConversationId
            state = ChannelConversationState(snapshot: snapshot, pending: state.pending)
            noticeArrival(among: snapshot.entries.compactMap(\.clientId) + (snapshot.waiting ?? []))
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
            case .entry(let entry) where entry.clientId != nil: noticeArrival(among: [entry.clientId].compactMap(\.self))
            case .waiting(let ids): noticeArrival(among: ids)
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

    /// A message whose reply was lost, put back in the composer, did reach the channel: it leaves the
    /// composer, unless the person changed it, and waits in the chat while it is queued.
    private func noticeArrival(among ids: [String]) {
        guard var message = channels?.drafts.arrived(among: ids, in: key) else { return }
        error = nil
        guard state.waiting?.contains(message.id) == true else { return }
        message.isTaken = true
        state.pending.append(message)
    }

    /// The conversation as the library holds it; sending stays off.
    private func loadSaved() async {
        guard let channels, let server = channels.library else { return }
        let main = channels.savedChat(channelID: key.channelID, conversationID: nil)
        mainID = main?.conversationID
        origin = nil
        guard let chat = channels.savedChat(channelID: key.channelID, conversationID: key.conversationID) else {
            viewedID = key.conversationID ?? mainID
            let pending = state.pending
            state = ChannelConversationState()
            state.pending = pending
            loading = false
            return
        }
        do {
            let items = try await server.call(SessionItems(sessionID: chat.session.id, beforeSequence: .max, limit: Self.savedPage))
            guard !Task.isCancelled else { return }
            viewedID = chat.conversationID
            state = ChannelConversationState(saved: items, conversationID: chat.conversationID, pending: state.pending,
                                             continuing: &savedToolEntry)
            if let oldest = items.first?.sequence, oldest > 1 {
                earlier = .saved(sessionID: chat.session.id, before: oldest)
            }
            error = nil
        } catch {
            self.error = error.localizedDescription
        }
        loading = false
    }

    /// The panes and Library jumps share one read. Reopening replaces the
    /// snapshot, so even a reply for the same conversation then belongs to
    /// the previous view and must not change the new cursor.
    func loadEarlier() async -> Bool {
        if let paging { return await paging.value }
        guard hasEarlier, let viewedID, let channels else { return false }
        let task = Task { @MainActor in
            defer { if !Task.isCancelled { paging = nil } }
            do {
                // Some pages contain only work the chat does not show.
                while let cursor = earlier, !Task.isCancelled {
                    let entries: [ChannelDisplayEntry]
                    let next: Cursor?
                    switch cursor {
                    case .live(let before):
                        let page = try await channels.call("conversation.history", [
                            "channelId": .string(key.channelID), "conversationId": .integer(Int64(viewedID)),
                            "beforeEntryId": .integer(Int64(before))
                        ], as: ChannelsWire.ConversationHistory.self)
                        guard !Task.isCancelled else { return false }
                        entries = page.entries.map(ChannelDisplayEntry.init)
                        if let id = page.beforeEntryId, id > 0, id < before {
                            next = .live(before: id)
                        } else {
                            next = nil
                        }
                    case .saved(let sessionID, let before):
                        guard let server = channels.library else { return false }
                        let items = try await server.call(SessionItems(sessionID: sessionID, beforeSequence: before,
                                                                        limit: Self.savedPage))
                        guard !Task.isCancelled else { return false }
                        entries = ChannelDisplayEntry.saved(items, conversationID: viewedID, continuing: &savedToolEntry)
                        if let oldest = items.first?.sequence, oldest > 1, oldest < before {
                            next = .saved(sessionID: sessionID, before: oldest)
                        } else {
                            next = nil
                        }
                    }
                    earlier = next
                    if !entries.isEmpty {
                        state.entries.insert(contentsOf: entries, at: 0)
                        return true
                    }
                }
            } catch {
                if !Task.isCancelled { self.error = error.localizedDescription }
            }
            return false
        }
        paging = task
        return await task.value
    }

    /// The most the channels runtime takes as one message's text.
    private static let maximumCharacters = 100_000

    /// Sends what the composer held. It is put back there, before anything typed since, when the channel
    /// did not take it, or when its answer was lost.
    func send(_ draft: ChannelDraftStore.Draft, context: String?) async {
        let text = draft.message, attachments = draft.attachments
        let drafts = channels?.drafts
        // The same draft as one whose answer was lost goes by the same name: the channel adds it once.
        let message = drafts?.unanswered(text, attachments, in: key)
            ?? .init(id: UUID().uuidString.lowercased(), text: text, attachments: attachments, after: state.entries.map(\.id).max() ?? 0)
        if await !deliver(message, context: context) { drafts?.putBack(draft, unanswered: message, in: key) }
    }

    /// Reports whether the channel has the message.
    private func deliver(_ message: ChannelConversationState.Pending, context: String?) async -> Bool {
        guard isReady, let viewedID, let channels else { return false }
        let pendingID = message.id, text = message.text, attachments = message.attachments
        if text.count > Self.maximumCharacters {
            error = "A message can have at most \(Self.maximumCharacters.formatted()) characters."
            return false
        }
        // `/goal OBJECTIVE` sets the conversation's goal in place of sending a message.
        if let goal = AgentMessageInput(text: text, attachments: attachments).goal { return await start(goal: goal) }
        // One put back after a failed send can have more than one message takes.
        do {
            try AgentMessageAttachmentLimits.check(sizes: attachments.files.map(\.sizeBytes))
            // The channels runtime counts a note or chat as a file too.
            guard attachments.count <= AgentMessageAttachmentLimits.maximumCount else {
                throw AgentMessageAttachmentError.tooManyFiles(maximum: AgentMessageAttachmentLimits.maximumCount)
            }
        } catch {
            self.error = error.localizedDescription
            return false
        }
        sending = true
        defer { sending = false }
        error = nil
        state.pending.append(message)
        var fields: [String: JSONValue] = ["channelId": .string(key.channelID), "conversationId": .integer(Int64(viewedID)),
                                           "text": .string(text), "clientId": .string(pendingID)]
        if let context, !context.isEmpty { fields["context"] = .string(context) }
        if let machine = channels.thisMachineID { fields["fromMachine"] = .string(machine) }
        let stops = stops
        do {
            let files = attachments.isEmpty ? [] : try await upload(attachments, with: channels)
            if let files, stops == self.stops {
                if !files.isEmpty {
                    fields["attachments"] = try JSONValue(encoding: files)
                    if let index = state.pending.firstIndex(where: { $0.id == pendingID }) { state.pending[index].files = files }
                }
                let reply = try await channels.call("message.send", fields)
                state.took(pendingID, again: reply["duplicate"] == .bool(true))
                return true
            }
        } catch {
            if stops == self.stops {
                // Only the answer was lost: it came, or it waits there.
                if state.waiting?.contains(pendingID) == true || !state.pending.contains(where: { $0.id == pendingID }) {
                    state.took(pendingID, again: false)
                    return true
                }
                self.error = error.localizedDescription
            }
        }
        state.pending.removeAll { $0.id == pendingID }
        return false
    }

    /// The message's files on the channel's machine, or nil when Stop came first.
    private func upload(_ attachments: [AgentMessageAttachmentDraft], with channels: ChannelsStore) async throws -> [Attachment]? {
        let (uploaded, finish) = AsyncThrowingStream<[Attachment], any Error>.makeStream()
        let channelID = key.channelID
        let work = Task {
            do {
                finish.yield(try await channels.attachments(attachments, for: channelID))
                finish.finish()
            } catch { finish.finish(throwing: error) }
        }
        stopUpload = {
            work.cancel()
            finish.finish()
        }
        defer { stopUpload = nil }
        for try await files in uploaded { return files }
        return nil
    }

    func stop() async {
        guard !stopping, let viewedID, let channels else { return }
        stopping = true
        stops += 1
        stopUpload?()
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

/// Text, attachments and citations not sent yet, by channel and conversation: they stay
/// with the channel when it moves to another machine.
@MainActor
@Observable
final class ChannelDraftStore {
    struct Draft: Equatable {
        var text = ""
        /// Files, already in this device's content store.
        var attachments: [AgentMessageAttachmentDraft] = []
        #if os(macOS)
        /// Text cited from the channel's replies, sent as quotes before the message.
        var citations: [ConversationCitation] = []
        #endif

        /// The text it is sent as.
        var message: String {
            #if os(macOS)
            let text = ConversationCitation.message(text, citing: citations)
            #endif
            return text.trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }
    /// Without the machine: a draft goes along when its channel moves to another.
    private struct Place: Hashable {
        let channelID: String
        let conversationID: Int?

        init(_ key: ChannelConversationKey) {
            channelID = key.channelID
            conversationID = key.conversationID
        }
    }
    private var drafts: [Place: Draft] = [:]
    /// The message last put back in each composer: whether the channel has it is not known.
    @ObservationIgnored private var unanswered: [Place: ChannelConversationState.Pending] = [:]

    subscript(key: ChannelConversationKey) -> Draft {
        get { drafts[Place(key)] ?? Draft() }
        set { drafts[Place(key)] = newValue == Draft() ? nil : newValue }
    }

    /// The message put back last, when this is the same one, unchanged. Whatever is sent now takes its place.
    func unanswered(_ text: String, _ attachments: [AgentMessageAttachmentDraft], in key: ChannelConversationKey) -> ChannelConversationState.Pending? {
        guard let message = unanswered.removeValue(forKey: Place(key)), message.text == text, message.attachments == attachments else { return nil }
        return message
    }

    func putBack(_ draft: Draft, unanswered message: ChannelConversationState.Pending, in key: ChannelConversationKey) {
        var restored = self[key]
        restored.text = [draft.text, restored.text].filter { !$0.isEmpty }.joined(separator: "\n")
        restored.attachments = draft.attachments + restored.attachments
        #if os(macOS)
        restored.citations = draft.citations + restored.citations
        #endif
        self[key] = restored
        unanswered[Place(key)] = message
    }

    /// The message put back last, when it is one of `ids`, which the channel has. It leaves the composer, unless it was changed.
    func arrived(among ids: [String], in key: ChannelConversationKey) -> ChannelConversationState.Pending? {
        guard let message = unanswered[Place(key)], ids.contains(message.id) else { return nil }
        unanswered[Place(key)] = nil
        let draft = self[key]
        if draft.message == message.text, draft.attachments == message.attachments { self[key] = Draft() }
        return message
    }
}
