import SwiftUI

/// A channel's main chat or one of its threads, followed on the channel's
/// machine while it shows, and read from the library while that machine is
/// away. The composer sits at the bottom; a thread started from a message
/// opens as its own page.
struct ChannelChatView: View {
    /// The window of recent messages shown at once, as on the Mac.
    private static let messagePage = 60

    @Bindable var model: MobileModel
    let channel: ChannelSummary
    /// nil is the main chat.
    let conversationID: Int?
    let embedded: Bool
    let menu: ChannelPageMenu
    @State private var attached: ChannelChatStore?
    @State private var following = true
    @State private var firstShownID: ChannelTurn.ID?
    @State private var expanded: Set<ChannelTurn.ID> = []
    @State private var loadingEarlier = false
    @State private var dismissedStatus: String?
    @State private var tasksExpanded = false

    private var channels: ChannelsStore { model.app.channels }
    private var controller: ChannelChatStore { channels.conversation(channelID: channel.id, conversationID: conversationID) }
    private var key: ChannelConversationKey { controller.key }
    private var state: ChannelConversationState { controller.state }
    private var entries: [ChannelDisplayEntry] { controller.visibleEntries }
    private var shownTurns: ArraySlice<ChannelTurn> {
        ChannelTurn.shown(controller.turns, from: firstShownID, newest: Self.messagePage)
    }
    private var threads: [ChannelThread] { channels.threads(for: channel.id) }
    private var thread: ChannelThread? { threads.first { $0.conversationId == (controller.viewedID ?? conversationID) } }
    private var isThread: Bool { conversationID != nil }
    private var fromThread: Bool { thread.map { $0.parentConversationId != controller.mainID } ?? false }
    private var isEmpty: Bool { !controller.hasEarlier && entries.isEmpty && state.pending.isEmpty && !state.running && state.streaming == nil }
    private var isNewThread: Bool { isThread && isEmpty }
    private var startingMessage: ChannelDisplayEntry? {
        guard isThread else { return nil }
        return controller.origin ?? thread.flatMap { thread in state.entries.first { $0.id == thread.forkedAt } }
    }

    var body: some View {
        ChannelPageFrame(title: isThread ? (thread?.label ?? "Untitled thread") : channel.name,
                     subtitle: ChannelsList.movingLabel(channel, channels: channels) ?? (isThread ? (fromThread ? "in a thread" : "in \(channel.name)") : channel.profileName.flatMap { $0.isEmpty ? nil : $0 }),
                     titleIsPlaceholder: isThread && thread?.title?.isEmpty != false,
                     embedded: embedded, actions: { menu }) {
            ChannelTranscriptScroll(startsAtTop: isNewThread, loading: controller.loading, following: $following) { proxy in
                if let startingMessage {
                    ChannelThreadOrigin {
                        if let sender = startingMessage.sender { ChannelSenderHeader(sender: sender) }
                        if !startingMessage.text.isEmpty {
                            ConversationResponse(content: startingMessage.text, isStreaming: false, showsCopyButton: false)
                        }
                        ChannelFiles(files: startingMessage.attachments)
                    }
                }
                transcript(proxy)
            }
            .environment(\.conversationTranscriptInteraction, ConversationTranscriptInteraction { following = false })
            .safeAreaInset(edge: .top, spacing: 0) { banner }
            .safeAreaInset(edge: .bottom, spacing: 0) { bottomStack }
        }
        .onAppear {
            guard attached == nil else { return }
            controller.attach()
            attached = controller
        }
        .onChange(of: entries.last?.id, initial: true) { _, _ in
            if !controller.loading { firstShownID = shownTurns.first?.id }
        }
        .onChange(of: controller.loading) { _, loading in
            firstShownID = loading ? nil : controller.turns.suffix(Self.messagePage).first?.id
        }
        .onDisappear {
            attached?.detach()
            attached = nil
        }
    }

    @ViewBuilder private func transcript(_ proxy: ScrollViewProxy) -> some View {
        if controller.loading && entries.isEmpty && state.pending.isEmpty {
            Text("Loading…").font(.callout).foregroundStyle(WovenPalette.mutedForeground)
                .frame(maxWidth: .infinity).padding(.top, 40)
        } else if isEmpty, startingMessage != nil {
            ChannelNewThreadNote(detail: "It picks up from the message you chose.")
        } else if isEmpty {
            ChannelsNotice(glyph: isThread ? .gitBranch : .bot,
                       title: isThread ? "New thread" : "Say hello to \(channel.name)",
                       detail: isThread ? "It picks up from the message you chose."
                           : "This is its main conversation. Start a thread from any message.")
        } else {
            let shown = shownTurns
            if shown.startIndex > 0 || controller.hasEarlier {
                Button(loadingEarlier ? "Loading…" : "Show earlier messages") {
                    following = false
                    loadingEarlier = true
                    Task { @MainActor in
                        defer { loadingEarlier = false }
                        if shown.startIndex == 0, !(await controller.loadEarlier()) { return }
                        let turns = controller.turns
                        guard let first = shown.first, let index = turns.firstIndex(where: { $0.id == first.id }) else { return }
                        firstShownID = turns[max(0, index - Self.messagePage)].id
                        await Task.yield()
                        proxy.scrollTo(first.id, anchor: .top)
                    }
                }
                .disabled(loadingEarlier)
                .font(.footnote)
                .buttonStyle(WovenQuietButtonStyle())
                .padding(.bottom, 20)
                .accessibilityIdentifier("channel-show-earlier")
            }
            LazyVStack(spacing: ConversationMetrics.turnGap) {
                ForEach(shown) { turn in
                    ChannelTurnView(turn: turn, expanded: $expanded) { entry in
                        ChannelEntryRow(entry: entry, replies: replies(to: entry), canStartThread: controller.isReady,
                                        onStartThread: { startThread(from: entry) }, onOpenThread: openThread)
                    }
                    .id(turn.id)
                }
                ForEach(state.pending) { item in ChannelPendingRow(message: item) }
                if !state.pending.isEmpty && !state.running && state.streaming == nil {
                    ChannelPendingWork()
                }
            }
        }
    }

    /// Threads hang off the message they were forked from, like replies.
    private func replies(to entry: ChannelDisplayEntry) -> [ChannelThread] {
        threads.filter { candidate in
            (candidate.parentConversationId == controller.viewedID || candidate.parentConversationId == entry.conversationId)
                && candidate.forkedAt == entry.id && candidate.conversationId != controller.viewedID
        }
    }

    // MARK: Banner and composer

    @ViewBuilder private var banner: some View {
        if let status = channel.modelStatus {
            let statusKey = "\(channel.id):\(status.kind):\(status.at ?? 0)"
            if statusKey != dismissedStatus {
                ChannelModelStatusBanner(text: ChannelModelStatusText(status: status, channelName: channel.name)) { dismissedStatus = statusKey }
                    .frame(maxWidth: 768)
                    .padding(.horizontal, 12)
                    .padding(.bottom, 6)
            }
        }
    }

    private var bottomStack: some View {
        VStack(alignment: .leading, spacing: 8) {
            // A failed reply already shows its error on the message itself; while
            // the channel's machine is away, the caption says why instead.
            ChannelComposerNotes(caption: controller.isReady ? nil : ChannelsStatusCaption.text(channels, channelID: channel.id),
                             error: channels.isLive(channel.id) && controller.error != entries.last?.error ? controller.error : nil) {
                controller.error = nil
            }
            ChannelSecretCard(channels: channels, controller: controller)
            if let goal = state.goal {
                ConversationGoalControls(objective: goal) { try await controller.setGoal(nil) }
                    .disabled(!controller.isReady)
            }
            ChannelComposer(draft: draftBinding, server: channels.library, identity: "channel:\(key.channelID):\(key.conversationID ?? 0)",
                        prompt: isThread ? "Reply in thread…" : "Message \(channel.name)…",
                        canSend: controller.isReady && !controller.sending,
                        onStop: state.running && controller.isReady && !controller.stopping ? { Task { await controller.stop() } } : nil,
                        onSend: send, onAttachFailed: { controller.error = $0 })
                .conversationTasksBadge(channels.interaction(for: key) == nil ? controller.taskProgress : nil, isExpanded: $tasksExpanded)
        }
        .frame(maxWidth: 768)
        .frame(maxWidth: .infinity)
        .padding(.horizontal, 12)
        .padding(.top, 6)
        .padding(.bottom, 6)
        .background { MobileBottomFade() }
    }

    private var draftBinding: Binding<ChannelDraftStore.Draft> {
        let key = key
        let drafts = channels.drafts
        return Binding(get: { drafts[key] }, set: { drafts[key] = $0 })
    }

    private func send() {
        let draft = channels.drafts[key]
        let text = draft.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty || !draft.attachments.isEmpty, controller.isReady, !controller.sending else { return }
        following = true
        // Cleared on the way out so typing keeps working; put back if the channel refuses it.
        channels.drafts[key] = ChannelDraftStore.Draft()
        let drafts = channels.drafts
        let key = key
        let controller = controller
        Task {
            if !(await controller.send(text: text, attachments: draft.attachments, context: nil)) {
                var restored = drafts[key]
                restored.text = restored.text.isEmpty ? draft.text : draft.text + "\n" + restored.text
                restored.attachments = draft.attachments + restored.attachments
                drafts[key] = restored
            }
        }
    }

    private func startThread(from entry: ChannelDisplayEntry) {
        let controller = controller
        Task {
            if let thread = await controller.startThread(from: entry) { openThread(thread.conversationId) }
        }
    }

    /// A thread opens as its own page: a phone is narrower than the Mac's side-by-side width.
    private func openThread(_ id: Int) {
        model.open(channel: ChannelTarget(machineID: key.machineID, channelID: channel.id, conversationID: id))
    }
}
