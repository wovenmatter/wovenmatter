import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// Where a failed reply's fix lives: provider sign-ins and keys, or the bot's model settings.
struct BotIssueActions {
    var openConnections: () -> Void = {}
    var openSettings: () -> Void = {}
}

extension EnvironmentValues {
    @Entry var botIssueActions = BotIssueActions()
}

/// The fixes for a failed reply: sign in (Subscriptions & API Keys) or change the model (Bot settings).
struct BotIssueButtons: View {
    enum Issue { case signIn, limit }
    let issue: Issue
    @Environment(\.botIssueActions) private var actions

    var body: some View {
        HStack(spacing: 8) {
            switch issue {
            case .signIn:
                Button("Open Subscriptions & API Keys", action: actions.openConnections)
                    .buttonStyle(WovenPrimaryButtonStyle())
                Button("Change model", action: actions.openSettings)
                    .buttonStyle(SettingsQuietButtonStyle())
            case .limit:
                Button("Change model", action: actions.openSettings)
                    .buttonStyle(WovenPrimaryButtonStyle())
                Button("Subscriptions & API Keys", action: actions.openConnections)
                    .buttonStyle(SettingsQuietButtonStyle())
            }
        }
        .font(.system(size: 12))
    }
}

/// A bot's channel or thread in a chat panel, from the bots' host.
struct BotConversationSurface: View {
    @Bindable var bots: BotsStore
    let panelID: ChatPanelID
    let target: BotTarget
    /// The window's active panel, whose chats are read as they show.
    let isActive: Bool
    let context: String?
    let headerInsets: BotHeaderInsets
    let focusGeneration: Int?
    let startsComposerCollapsed: Bool
    let showsClosePanel: Bool
    let showsAddPanel: Bool
    let onActivate: () -> Void
    let onClosePanel: () -> Void
    let onAddPanel: () -> Void
    let onRoute: (BotTarget) -> Void
    let onOpenLink: (URL) -> Void
    let onOpenSettings: () -> Void
    var onOpenConnections: () -> Void = {}
    /// This machine's Profiles page, where a bot's model changes; Bot settings when unset.
    var onOpenProfiles: (() -> Void)?

    /// The target belongs to the bots' host; one left from a former host does not.
    private var isOnHost: Bool { bots.hostMachineID == target.machineID }
    private var bot: PiBotSummary? { isOnHost ? bots.bots.first { $0.id == target.botID } : nil }

    var body: some View {
        Group {
            if isOnHost, bots.isAvailable || bots.isReadingSaved {
                content
            } else {
                unavailable
            }
        }
        .simultaneousGesture(TapGesture().onEnded { onActivate() })
        .environment(\.botIssueActions, BotIssueActions(openConnections: onOpenConnections,
                                                        openSettings: onOpenProfiles ?? onOpenSettings))
        // A provider connected in Settings, or by another client, ends first-run setup here.
        .task(id: target.botID) { await bots.refreshOnboarding() }
    }

    @ViewBuilder private var content: some View {
            if bots.onboarding?.needed == true {
                ZStack {
                    BotOnboardingView(bots: bots, onOpenConnections: onOpenConnections)
                    controls
                }
            } else if target.isForum {
                forum
            } else if let bot {
                BotConversationWorkspace(
                    bots: bots,
                    bot: bot,
                    target: target,
                    isActive: isActive,
                    context: context,
                    headerInsets: headerInsets,
                    focusGeneration: focusGeneration,
                    startsComposerCollapsed: startsComposerCollapsed,
                    showsClosePanel: showsClosePanel,
                    showsAddPanel: showsAddPanel,
                    onActivate: onActivate,
                    onClosePanel: onClosePanel,
                    onAddPanel: onAddPanel,
                    onRoute: onRoute,
                    onOpenLink: onOpenLink
                )
            } else if bots.hasLoadedBots {
                ZStack {
                    ConversationEmptyState(icon: .bot, title: "This bot was deleted",
                        detail: "Restore it from Settings → Bots, or choose another bot.")
                    controls
                }
            } else {
                unavailable
            }
    }

    /// The Forum takes a bot's place in the panel.
    private var forum: some View {
            ForumWorkspace(
                bots: bots,
                target: target,
                isActive: isActive,
                context: context,
                headerInsets: headerInsets,
                focusGeneration: focusGeneration,
                startsComposerCollapsed: startsComposerCollapsed,
                showsClosePanel: showsClosePanel,
                showsAddPanel: showsAddPanel,
                onActivate: onActivate,
                onClosePanel: onClosePanel,
                onAddPanel: onAddPanel,
                onRoute: onRoute,
                onOpenLink: onOpenLink
            )
    }

    private var unavailable: some View {
        ZStack {
            BotsUnavailableView(bots: isOnHost ? bots : nil, onOpenSettings: onOpenSettings)
            controls
        }
    }

    /// The same side-of-composer placement regular chats use for panel controls.
    @ViewBuilder private var controls: some View {
        if showsClosePanel || showsAddPanel {
            VStack {
                Spacer()
                HStack {
                    if showsClosePanel {
                        PanelControlButton(glyph: .panelRightOpen, accessibilityLabel: "Remove panel", help: "Remove panel", action: onClosePanel)
                    }
                    Spacer()
                    if showsAddPanel {
                        PanelControlButton(glyph: .panelLeftOpen, accessibilityLabel: "Add panel", help: "Add panel", action: onAddPanel)
                    }
                }
                .padding(.horizontal, 6)
                .padding(.bottom, ConversationComposer.verticalPadding)
            }
        }
    }
}

/// A thread beside its channel: where the split starts and how far the divider moves.
enum BotThreadSplit {
    static let wideWidth: CGFloat = 760
    static let minimumThreadWidth: CGFloat = 340
    static let minimumMainWidth: CGFloat = 360

    static func clamped(_ width: CGFloat, available: CGFloat) -> CGFloat {
        max(minimumThreadWidth, min(available - minimumMainWidth, width))
    }
}

/// The divider between a channel and the thread beside it.
struct BotThreadResizer: View {
    @Binding var threadWidth: CGFloat
    let available: CGFloat
    @State private var dragStartWidth: CGFloat?

    var body: some View {
        Rectangle()
            .fill(WovenPalette.foreground.opacity(0.08))
            .frame(width: 1)
            .overlay {
                Color.clear
                    .frame(width: 9)
                    .contentShape(Rectangle())
                    .pointerStyle(.columnResize)
                    .gesture(DragGesture(minimumDistance: 1, coordinateSpace: .global)
                        .onChanged { value in
                            let start = dragStartWidth ?? BotThreadSplit.clamped(threadWidth, available: available)
                            dragStartWidth = start
                            threadWidth = BotThreadSplit.clamped(start - value.translation.width, available: available)
                        }
                        .onEnded { _ in dragStartWidth = nil })
            }
            .accessibilityElement()
            .accessibilityLabel("Resize thread pane")
            .accessibilityValue("\(Int(BotThreadSplit.clamped(threadWidth, available: available))) points")
            .accessibilityAdjustableAction { direction in
                let step: CGFloat = direction == .increment ? 24 : -24
                threadWidth = BotThreadSplit.clamped(threadWidth + step, available: available)
            }
    }
}

/// Marks a main channel or the Forum read while it shows beside a thread in the active panel.
/// The panel's own target, the thread, is marked by `WorkspaceView` as a chat is.
struct MarksBotChatRead: ViewModifier {
    let bots: BotsStore
    let target: BotTarget
    let active: Bool

    func body(content: Content) -> some View {
        content
            .onAppear { if active { bots.markRead(target) } }
            .onChange(of: active) { _, active in if active { bots.markRead(target) } }
            // A reply that arrives while it shows is seen as it arrives.
            .onChange(of: bots.isUnread(target)) { _, unread in if unread, active { bots.markRead(target) } }
    }
}

/// The main channel and, on wide panels, a thread beside it. Narrow panels show one at a time.
private struct BotConversationWorkspace: View {
    @Bindable var bots: BotsStore
    let bot: PiBotSummary
    let target: BotTarget
    let isActive: Bool
    let context: String?
    let headerInsets: BotHeaderInsets
    let focusGeneration: Int?
    let startsComposerCollapsed: Bool
    let showsClosePanel: Bool
    let showsAddPanel: Bool
    let onActivate: () -> Void
    let onClosePanel: () -> Void
    let onAddPanel: () -> Void
    let onRoute: (BotTarget) -> Void
    let onOpenLink: (URL) -> Void
    @State private var threadWidth: CGFloat = 440

    var body: some View {
        GeometryReader { geometry in
            let wide = geometry.size.width >= BotThreadSplit.wideWidth
            let split = target.conversationID != nil && target.showsThreadBesideMain && wide
            HStack(spacing: 0) {
                if split {
                    pane(conversationID: nil, insets: BotHeaderInsets(left: headerInsets.left, right: 0),
                         showsClose: showsClosePanel, showsAdd: false)
                        .modifier(MarksBotChatRead(bots: bots, target: BotTarget(machineID: target.machineID, botID: bot.id),
                                                   active: isActive))
                    BotThreadResizer(threadWidth: $threadWidth, available: geometry.size.width)
                    threadPane(wide: wide, split: true, insets: BotHeaderInsets(left: 0, right: headerInsets.right), showsClose: false, showsAdd: showsAddPanel)
                        .frame(width: BotThreadSplit.clamped(threadWidth, available: geometry.size.width))
                } else if target.conversationID != nil {
                    threadPane(wide: wide, split: false, insets: headerInsets, showsClose: showsClosePanel, showsAdd: showsAddPanel)
                } else {
                    pane(conversationID: nil, insets: headerInsets, showsClose: showsClosePanel, showsAdd: showsAddPanel)
                }
            }
        }
    }

    private func pane(conversationID: Int?, insets: BotHeaderInsets, showsClose: Bool, showsAdd: Bool,
                      actions: [BotPaneAction] = []) -> some View {
        BotConversationPane(
            bots: bots,
            bot: bot,
            controller: bots.conversation(botID: bot.id, conversationID: conversationID),
            context: context,
            headerInsets: insets,
            headerActions: actions,
            focusGeneration: focusGeneration,
            startsComposerCollapsed: startsComposerCollapsed,
            showsClosePanel: showsClose,
            showsAddPanel: showsAdd,
            onActivate: onActivate,
            onClosePanel: onClosePanel,
            onAddPanel: onAddPanel,
            onOpenThread: { onRoute(BotTarget(machineID: target.machineID, botID: bot.id, conversationID: $0, showsThreadBesideMain: true)) },
            onOpenLink: onOpenLink
        )
        .id(BotConversationKey(machineID: target.machineID, botID: bot.id, conversationID: conversationID))
    }

    private func threadPane(wide: Bool, split: Bool, insets: BotHeaderInsets, showsClose: Bool, showsAdd: Bool) -> some View {
        let conversationID = target.conversationID
        var actions: [BotPaneAction] = []
        if wide {
            actions.append(BotPaneAction(glyph: split ? .maximize : .columns,
                title: split ? "Expand thread" : "Show beside Main") {
                onRoute(BotTarget(machineID: target.machineID, botID: bot.id, conversationID: conversationID, showsThreadBesideMain: !split))
            })
        }
        actions.append(BotPaneAction(glyph: .close, title: "Back to Main") {
            onRoute(BotTarget(machineID: target.machineID, botID: bot.id))
        })
        return pane(conversationID: conversationID, insets: insets, showsClose: showsClose, showsAdd: showsAdd, actions: actions)
    }
}

struct BotPaneAction: Identifiable {
    let glyph: LucideGlyph
    let title: String
    let action: () -> Void
    var id: String { title }
}

/// Room for native controls floating over the header at the window's edges.
struct BotHeaderInsets: Equatable {
    var left: CGFloat
    var right: CGFloat
}

private struct BotConversationPane: View {
    /// The window of recent messages rendered at once, like a regular chat's message page.
    private static let messagePage = 60
    private static let endID = "bot-chat-end"

    @Bindable var bots: BotsStore
    let bot: PiBotSummary
    let controller: BotChatStore
    let context: String?
    let headerInsets: BotHeaderInsets
    let headerActions: [BotPaneAction]
    let focusGeneration: Int?
    let startsComposerCollapsed: Bool
    let showsClosePanel: Bool
    let showsAddPanel: Bool
    let onActivate: () -> Void
    let onClosePanel: () -> Void
    let onAddPanel: () -> Void
    let onOpenThread: (Int) -> Void
    let onOpenLink: (URL) -> Void

    @Environment(\.wovenTheme) private var theme
    @State private var attached: BotChatStore?
    @State private var following = true
    /// The newest content is out of view or behind the composer stack.
    @State private var endObscured = false
    @State private var isUserScrolling = false
    @State private var shownMessages = BotConversationPane.messagePage
    @State private var bottomStackHeight: CGFloat = 0
    @State private var composerCollapseOverride: Bool?
    @State private var dismissedStatus: String?
    /// The message the Library asked to show, marked for a moment.
    @State private var highlightedID: Int?

    private var key: BotConversationKey { controller.key }
    private var threads: [PiBotThread] { bots.threads(for: bot.id) }
    private var thread: PiBotThread? { threads.first { $0.conversationId == controller.viewedID } }
    private var isThread: Bool { controller.isThread }
    private var fromThread: Bool { thread.map { $0.parentConversationId != controller.mainID } ?? false }
    private var entries: [PiBotDisplayEntry] { controller.visibleEntries }
    private var state: PiBotConversationState { controller.state }
    private var isEmpty: Bool { entries.isEmpty && state.pending.isEmpty && !state.running && state.streaming == nil }
    private var isNewThread: Bool { key.conversationID != nil && isEmpty }
    private var startingMessage: PiBotDisplayEntry? {
        guard isThread else { return nil }
        return controller.origin ?? thread.flatMap { thread in state.entries.first { $0.id == thread.forkedAt } }
    }

    /// Threads hang off the message they were forked from, like replies.
    private func replies(to entry: PiBotDisplayEntry) -> [PiBotThread] {
        threads.filter { candidate in
            (candidate.parentConversationId == controller.viewedID || candidate.parentConversationId == entry.conversationId)
                && candidate.forkedAt == entry.id && candidate.conversationId != controller.viewedID
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            if let status = bot.modelStatus, let statusKey = statusKey(status), statusKey != dismissedStatus {
                BotModelStatusBanner(text: PiBotModelStatusText(status: status, botName: bot.name),
                                     showsFixes: status.kind == .paused || status.kind == .fallback) { dismissedStatus = statusKey }
                    .frame(maxWidth: ConversationMetrics.column)
                    .padding(.horizontal, 32)
                    .padding(.bottom, 8)
            }
            ZStack(alignment: .bottom) {
                transcript
                bottomStack
            }
        }
        .background(theme.palette.workspace)
        .environment(\.conversationLinkHandler, onOpenLink)
        .onAppear {
            guard attached == nil else { return }
            controller.attach()
            attached = controller
        }
        .onDisappear {
            attached?.detach()
            attached = nil
        }
    }

    private func statusKey(_ status: PiBotSummary.ModelStatus) -> String? {
        "\(bot.id):\(status.kind):\(status.at ?? 0)"
    }

    // MARK: Header

    private var header: some View {
        HStack(spacing: 8) {
            Text(isThread ? (thread?.label ?? "Untitled thread") : bot.name)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(isThread && thread?.title?.isEmpty != false ? WovenPalette.mutedForeground : WovenPalette.foreground)
                .lineLimit(1)
            if isThread {
                Text(fromThread ? "in a thread" : "in \(bot.name)")
                    .font(.system(size: 12))
                    .foregroundStyle(WovenPalette.mutedForeground)
                    .lineLimit(1)
            }
            Spacer(minLength: 8)
            if let profile = bot.profileName, !profile.isEmpty {
                Text(profile)
                    .font(.system(size: 12))
                    .foregroundStyle(WovenPalette.mutedForeground)
                    .lineLimit(1)
                    .help("Profile")
            }
            ForEach(headerActions) { item in
                Button(action: item.action) {
                    LucideIcon(glyph: item.glyph, size: 14)
                        .frame(width: 28, height: 28)
                        .contentShape(Rectangle())
                }
                .buttonStyle(WovenIconButtonStyle())
                .accessibilityLabel(item.title)
                .help(item.title)
            }
        }
        .padding(.leading, 16 + headerInsets.left)
        .padding(.trailing, 10 + headerInsets.right)
        .frame(height: 44)
        .padding(.top, 8)
    }

    // MARK: Transcript

    private var transcript: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(spacing: 0) {
                    if let startingMessage {
                        BotThreadOrigin(entry: startingMessage, botName: bot.name)
                            .padding(.bottom, 20)
                    }
                    transcriptContent(proxy)
                    Color.clear
                        .frame(height: bottomClearance)
                        .id(Self.endID)
                }
                .frame(maxWidth: ConversationMetrics.column)
                .frame(maxWidth: .infinity)
                .padding(.horizontal, 32)
                .padding(.top, 16)
            }
            .scrollIndicators(.never)
            // Opening or selecting something is the reader taking over: the
            // newest reply no longer pulls the view down.
            .environment(\.conversationTranscriptInteraction) { following = false }
            .defaultScrollAnchor(isNewThread ? .top : .bottom, for: .initialOffset)
            .defaultScrollAnchor(.top, for: .sizeChanges)
            .onScrollPhaseChange { _, phase in
                isUserScrolling = phase == .interacting || phase == .tracking || phase == .decelerating
            }
            .onScrollGeometryChange(for: ConversationGeometry.self) { geometry in
                ConversationGeometry(geometry)
            } action: { old, new in
                if new.isObscured != endObscured { endObscured = new.isObscured }
                let resized = old.contentHeight != new.contentHeight || old.viewportHeight != new.viewportHeight
                if isNewThread {
                    // A new thread opens at the top, with its starting message in view.
                } else if resized, following, !isUserScrolling {
                    Task { @MainActor in
                        await Task.yield()
                        guard following, !isUserScrolling else { return }
                        proxy.scrollTo(Self.endID, anchor: .bottom)
                    }
                } else if !resized || isUserScrolling {
                    // Any movement of the reader's own decides whether the newest reply stays in view.
                    following = new.isAtLiveEdge
                }
            }
            .onChange(of: controller.loading) { _, loading in
                guard !loading, following, !isNewThread else { return }
                jumpToEnd(proxy)
            }
            // A conversation already loaded opens at its newest message, too.
            .onAppear {
                guard !controller.loading, following, !isNewThread else { return }
                jumpToEnd(proxy)
            }
            .conversationEdges(stackHeight: bottomStackHeight, jumpLabel: following || !endObscured ? nil : "Latest reply") {
                following = true
                jumpToEnd(proxy)
            }
            .task(id: BotPendingJump(target: bots.pendingMessage, loading: controller.loading)) {
                await showPendingMessage(proxy)
            }
        }
        .simultaneousGesture(TapGesture().onEnded { onActivate() })
    }

    /// Scrolls to the message the Library chose, once this conversation has
    /// loaded, paging in earlier saved messages until it is there.
    private func showPendingMessage(_ proxy: ScrollViewProxy) async {
        guard let target = bots.pendingMessage, target.botID == key.botID, !controller.loading,
              target.conversationID == controller.viewedID, let id = controller.shownID(of: target) else { return }
        var pages = 0
        while !entries.contains(where: { $0.id == id }), controller.hasEarlierSaved, pages < 50, !Task.isCancelled {
            await controller.loadEarlierSaved()
            pages += 1
        }
        guard !Task.isCancelled else { return }
        bots.pendingMessage = nil
        guard let index = entries.firstIndex(where: { $0.id == id }) else { return }
        following = false
        shownMessages = max(shownMessages, entries.count - index)
        await Task.yield()
        try? await Task.sleep(for: .milliseconds(100))
        proxy.scrollTo(id, anchor: .top)
        highlightedID = id
        try? await Task.sleep(for: .seconds(2))
        if highlightedID == id { highlightedID = nil }
    }

    private func jumpToEnd(_ proxy: ScrollViewProxy) {
        Task { @MainActor in
            await Task.yield()
            proxy.scrollTo(Self.endID, anchor: .bottom)
        }
    }

    @ViewBuilder private func transcriptContent(_ proxy: ScrollViewProxy) -> some View {
        if controller.loading && entries.isEmpty && state.pending.isEmpty {
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text("Loading…").font(.system(size: 13)).foregroundStyle(WovenPalette.mutedForeground)
            }
            .frame(maxWidth: .infinity)
            .padding(.top, 40)
        } else if isEmpty, startingMessage != nil {
            VStack(spacing: 4) {
                Text("New thread").font(.system(size: 15, weight: .semibold))
                Text("It picks up from the message you chose.")
                    .font(.system(size: 13))
                    .foregroundStyle(WovenPalette.mutedForeground)
            }
            .multilineTextAlignment(.center)
            .frame(maxWidth: .infinity)
            .padding(.top, 12)
        } else if isEmpty {
            ConversationEmptyState(
                icon: isThread ? .gitBranch : .bot,
                title: isThread ? "New thread" : "Say hello to \(bot.name)",
                detail: isThread ? "It picks up from the message you chose." : "This is its main conversation. Start a thread from any message."
            )
        } else {
            let hidden = max(0, entries.count - shownMessages)
            if hidden > 0 || controller.hasEarlierSaved, let firstShown = entries[hidden...].first {
                Button("Show earlier messages") {
                    following = false
                    shownMessages += Self.messagePage
                    Task { @MainActor in
                        if hidden == 0 { await controller.loadEarlierSaved() }
                        await Task.yield()
                        proxy.scrollTo(firstShown.id, anchor: .top)
                    }
                }
                .buttonStyle(SettingsQuietButtonStyle())
                .padding(.bottom, 24)
            }
            VStack(spacing: 12) {
                ForEach(entries[hidden...]) { entry in
                    BotMessageRow(
                        entry: entry,
                        botName: bot.name,
                        replies: replies(to: entry),
                        canStartThread: controller.isReady,
                        onStartThread: { startThread(from: entry) },
                        onOpenThread: onOpenThread
                    )
                    .background(entry.id == highlightedID ? theme.palette.themeWhisper : Color.clear,
                                in: RoundedRectangle(cornerRadius: WovenMetrics.controlRadius, style: .continuous))
                    .id(entry.id)
                }
                ForEach(state.pending) { item in
                    BotPendingMessage(text: item.text)
                }
                if state.streaming != nil || state.running {
                    BotStreamingMessage(botName: bot.name, text: state.streaming)
                }
            }
        }
    }

    private func startThread(from entry: PiBotDisplayEntry) {
        Task {
            if let thread = await controller.startThread(from: entry) {
                onOpenThread(thread.conversationId)
            }
        }
    }

    // MARK: Composer

    private var bottomClearance: CGFloat {
        CGFloat(ConversationBottomOverlayLayout.scrollClearance(stackHeight: Double(bottomStackHeight)))
    }

    private var bottomStack: some View {
        VStack(spacing: 8) {
            // A failed reply already shows its error on the message itself.
            if let error = controller.error, error != entries.last?.error {
                BotDismissibleError(text: error) { controller.error = nil }
                    .frame(maxWidth: ConversationMetrics.column)
            }
            composer
                .frame(maxWidth: ConversationMetrics.column)
        }
        .frame(maxWidth: .infinity)
        .padding(.horizontal, ConversationMetrics.sideInset)
        .conversationPanelControls {
            if showsClosePanel {
                PanelControlButton(glyph: .panelRightOpen, accessibilityLabel: "Remove panel", help: "Remove panel", action: onClosePanel)
            }
        } trailing: {
            if showsAddPanel {
                PanelControlButton(glyph: .panelLeftOpen, accessibilityLabel: "Add panel", help: "Add panel", action: onAddPanel)
            }
        }
        .padding(.top, 8)
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { bottomStackHeight = max(0, $0) }
        .padding(.bottom, ConversationBottomOverlayLayout.bottomOffset)
    }

    private var draftBinding: Binding<String> {
        let key = key
        let drafts = bots.drafts
        return Binding(get: { drafts[key].text }, set: { drafts[key].text = $0 })
    }

    private var composerAttachments: [AgentMessageAttachmentDraft] {
        bots.drafts[key].images.map(AgentMessageAttachmentDraft.file) + bots.drafts[key].attachments.map { file in
            .file(AgentFileAttachmentDraft(id: file.id, kind: .file, fileName: file.name, mimeType: "text/plain",
                sizeBytes: Int64(file.text.utf8.count), contentHash: "", localURL: file.url))
        }
    }

    private var stopAction: (() -> Void)? {
        guard state.running, controller.isReady, !controller.stopping else { return nil }
        return { stop() }
    }

    private var escapeAction: (() -> Bool)? {
        guard state.running, controller.isReady else { return nil }
        return {
            stop()
            return true
        }
    }

    private var composer: some View {
        let ready = controller.isReady
        let placeholder = !ready ? (bots.isReadingSaved ? "\(bots.displayName) is unavailable" : "Connecting…")
            : isThread ? "Reply in thread…" : "Message \(bot.name)…"
        return ConversationComposer(
            placeholder: placeholder,
            draft: draftBinding,
            attachedNoteTitle: nil,
            attachments: composerAttachments,
            agentTools: nil,
            sessionID: nil,
            supportsGoals: false,
            showsSessionControls: false,
            showsPermissionControl: false,
            sessionMetadataLoading: false,
            sessionMetadata: nil,
            sessionControlsDisabled: true,
            sendDisabled: !ready || controller.sending,
            startsCollapsed: startsComposerCollapsed,
            collapseOverride: $composerCollapseOverride,
            focusRequestGeneration: focusGeneration,
            onActivate: onActivate,
            onSelectModel: nil,
            onSelectThinking: nil,
            onSelectPermission: nil,
            onAttachmentAction: { _ in chooseFiles() },
            onRemoveAttachment: { id in
                bots.drafts[key].attachments.removeAll { $0.id == id }
                bots.drafts[key].images.removeAll { $0.id == id }
            },
            onOpenAttachment: { NSWorkspace.shared.open($0.localURL) },
            onDropFiles: attach,
            onCommandNavigation: { _ in false },
            onSend: send,
            onStop: stopAction,
            directAttachmentLabel: "Attach images, text or code files",
            onEscapeKey: escapeAction
        )
    }

    private func chooseFiles() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.allowedContentTypes = PiBotAttachmentDraft.choosableTypes
        panel.message = "Choose images, or text or code files each smaller than 80 KB."
        panel.begin { response in
            guard response == .OK else { return }
            _ = attach(panel.urls)
        }
    }

    private func attach(_ urls: [URL]) -> Bool {
        let drafts = bots.drafts
        let key = key
        let controller = controller
        let server = bots.server
        Task {
            do {
                let added = try await PiBotAttachmentDraft.stage(urls, server: server)
                try drafts[key].add(text: added.text, images: added.images)
                controller.error = nil
            } catch {
                controller.error = error.localizedDescription
            }
            ComposerNativeTextView.releaseTemporaryAttachments(urls)
        }
        return true
    }

    private func send() {
        let draft = bots.drafts[key]
        let text = PiBotAttachmentDraft.message(draft: draft.text, attachments: draft.attachments)
        guard !text.isEmpty || !draft.images.isEmpty, controller.isReady, !controller.sending else { return }
        following = true
        // Cleared on the way out so typing keeps working; put back if the server refuses it.
        bots.drafts[key] = BotDraftStore.Draft()
        let drafts = bots.drafts
        let key = key
        Task {
            let sent = await controller.send(text: text, images: draft.images.map(\.attachment), context: context)
            if !sent {
                var restored = drafts[key]
                restored.text = restored.text.isEmpty ? draft.text : draft.text + "\n" + restored.text
                restored.attachments = draft.attachments + restored.attachments
                restored.images = draft.images + restored.images
                drafts[key] = restored
            }
        }
    }

    private func stop() {
        Task { await controller.stop() }
    }
}

private struct BotMessageRow: View {
    let entry: PiBotDisplayEntry
    let botName: String
    let replies: [PiBotThread]
    let canStartThread: Bool
    let onStartThread: () -> Void
    let onOpenThread: (Int) -> Void
    private enum Action: Hashable { case copy, startThread }
    @State private var hovering = false
    @State private var copied = false
    @FocusState private var focusedAction: Action?

    private var visualReplyOnly: Bool { entry.text.isEmpty && !entry.visualReplies.isEmpty && entry.attachments.isEmpty && entry.error == nil }

    var body: some View {
        ConversationMessageRowLayout(trailing: entry.isUser) {
            VStack(alignment: entry.isUser ? .trailing : .leading, spacing: ConversationMetrics.labelGap) {
                // A visual reply on its own continues the reply above it.
                if !entry.isUser && !visualReplyOnly {
                    Text(botName)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(WovenPalette.foreground)
                }
                if entry.isUser, !entry.attachments.isEmpty {
                    ConversationUserBubble(content: entry.text.trimmingCharacters(in: .whitespacesAndNewlines), hasAttachments: true) {
                        ConversationAttachmentImages(images: entry.attachments)
                    }
                } else if !entry.text.isEmpty {
                    if entry.isUser {
                        ConversationUserBubble(content: entry.text.trimmingCharacters(in: .whitespacesAndNewlines)) { EmptyView() }
                    } else {
                        ConversationResponse(content: entry.text, isStreaming: false, showsCopyButton: false)
                    }
                }
                // The files the bot handed back with `send_file`.
                if !entry.isUser, !entry.attachments.isEmpty {
                    ConversationHandedFiles(files: entry.attachments)
                }
                ForEach(entry.visualReplies, id: \.id) { reply in
                    ConversationHTMLRenderView(reference: reply)
                }
                if entry.isStopped {
                    Text("Stopped")
                        .font(.system(size: 11.5))
                        .foregroundStyle(WovenPalette.mutedForeground)
                }
                if let error = entry.error {
                    InlineError(text: error)
                    if entry.needsSignIn { BotIssueButtons(issue: .signIn) }
                    else if entry.hitLimit { BotIssueButtons(issue: .limit) }
                }
                if !replies.isEmpty {
                    BotThreadReplies(replies: replies, onOpen: onOpenThread)
                }
                if !visualReplyOnly { actions }
            }
            .frame(maxWidth: entry.isUser ? nil : .infinity, alignment: entry.isUser ? .trailing : .leading)
        }
        .fixedSize(horizontal: false, vertical: true)
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
    }

    private var actions: some View {
        HStack(spacing: 4) {
            Button {
                NSPasteboard.general.clearContents()
                copied = NSPasteboard.general.setString(entry.text, forType: .string)
            } label: {
                LucideIcon(glyph: copied ? .check : .copy, size: 13)
                    .frame(width: 24, height: 24)
                    .contentShape(Rectangle())
            }
            .buttonStyle(WovenIconButtonStyle())
            .focused($focusedAction, equals: .copy)
            .help("Copy message")
            .accessibilityLabel(copied ? "Message copied" : "Copy message")
            if canStartThread {
                Button(action: onStartThread) {
                    HStack(spacing: 5) {
                        LucideIcon(glyph: .gitBranch, size: 12)
                        Text("Start thread").font(.system(size: 11.5, weight: .medium))
                    }
                    .padding(.horizontal, 6)
                    .frame(height: 24)
                    .contentShape(Rectangle())
                }
                .buttonStyle(WovenIconButtonStyle())
                .focused($focusedAction, equals: .startThread)
            }
        }
        // Nearly invisible rather than hidden, so VoiceOver and the keyboard still reach them.
        .opacity(hovering || focusedAction != nil ? 1 : 0.001)
        .onChange(of: hovering) { _, isHovering in if !isHovering { copied = false } }
    }
}

private struct BotThreadReplies: View {
    let replies: [PiBotThread]
    let onOpen: (Int) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            ForEach(replies) { reply in
                Button { onOpen(reply.conversationId) } label: {
                    HStack(spacing: 6) {
                        LucideIcon(glyph: .messageSquareReply, size: 12)
                        Text(reply.label)
                            .font(.system(size: 12, weight: .medium))
                            .lineLimit(1)
                    }
                    .foregroundStyle(reply.title?.isEmpty == false ? WovenPalette.success : WovenPalette.mutedForeground)
                    .padding(.horizontal, 6)
                    .frame(height: 24)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Open thread: \(reply.label)")
            }
        }
    }
}

private struct BotThreadOrigin: View {
    let entry: PiBotDisplayEntry
    let botName: String
    @Environment(\.wovenTheme) private var theme

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Started from")
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(WovenPalette.mutedForeground)
            if entry.isUser {
                Text(entry.text)
                    .font(.system(size: 13))
                    .textSelection(.enabled)
            } else {
                Text(botName).font(.system(size: 12, weight: .medium))
                ConversationResponse(content: entry.text, isStreaming: false, showsCopyButton: false)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .background(theme.palette.themeWhisper, in: RoundedRectangle(cornerRadius: WovenMetrics.cardRadius, style: .continuous))
    }
}

struct BotPendingMessage: View {
    let text: String

    var body: some View {
        ConversationMessageRowLayout {
            ConversationUserBubble(content: text) { EmptyView() }
                .opacity(0.6)
        }
        .fixedSize(horizontal: false, vertical: true)
    }
}

private struct BotStreamingMessage: View {
    let botName: String
    let text: String?

    var body: some View {
        VStack(alignment: .leading, spacing: ConversationMetrics.labelGap) {
            Text(botName)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(WovenPalette.foreground)
            if let text, !text.isEmpty {
                ConversationResponse(content: text, isStreaming: true, showsCopyButton: false)
                ConversationRunningDots()
            } else {
                ConversationThinkingLabel(text: "Thinking…")
                ConversationRunningDots().padding(.leading, ConversationMetrics.textInset)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }
}

struct BotModelStatusBanner: View {
    let text: PiBotModelStatusText
    var showsFixes = false
    let onDismiss: () -> Void

    private var tint: Color {
        switch text.tone {
        case .success: WovenPalette.success
        case .warning: WovenPalette.warning
        case .error: WovenPalette.danger
        }
    }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 9) {
            LucideIcon(glyph: text.tone == .success ? .circleCheck : .alertCircle, size: 15)
                .foregroundStyle(tint)
                .alignmentGuide(.firstTextBaseline) { $0[.bottom] - 2 }
            VStack(alignment: .leading, spacing: 2) {
                Text(text.title).font(.system(size: 12.5, weight: .medium))
                ForEach(text.lines, id: \.self) { line in
                    Text(line)
                        .font(.system(size: 12))
                        .foregroundStyle(WovenPalette.mutedForeground)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if showsFixes { BotIssueButtons(issue: .limit).padding(.top, 4) }
            }
            Spacer(minLength: 8)
            Button("Dismiss", action: onDismiss)
                .buttonStyle(SettingsQuietButtonStyle())
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(tint.opacity(0.08))
        .clipShape(RoundedRectangle(cornerRadius: WovenMetrics.controlRadius, style: .continuous))
        .accessibilityElement(children: .contain)
    }
}

struct BotDismissibleError: View {
    let text: String
    let onDismiss: () -> Void

    var body: some View {
        HStack(spacing: 9) {
            LucideIcon(glyph: .alertCircle, size: 15)
            Text(text).lineLimit(3)
            Spacer(minLength: 8)
            Button(action: onDismiss) {
                LucideIcon(glyph: .close, size: 12)
                    .frame(width: 22, height: 22)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Dismiss")
        }
        .font(.system(size: 12))
        .foregroundStyle(WovenPalette.danger)
        .padding(.leading, 12)
        .padding(.trailing, 6)
        .padding(.vertical, 6)
        .background(WovenPalette.danger.opacity(0.07))
        .clipShape(RoundedRectangle(cornerRadius: WovenMetrics.controlRadius, style: .continuous))
    }
}

struct BotsUnavailableView: View {
    /// The bots, when the chat belongs to their host.
    let bots: BotsStore?
    let onOpenSettings: () -> Void

    var body: some View {
        VStack(spacing: 10) {
            if bots?.state == .starting || bots?.state == .ready {
                ProgressView().controlSize(.small)
            } else {
                LucideIcon(glyph: .bot, size: 20)
            }
            Text(title).font(.system(size: 15, weight: .semibold))
            if let detail {
                Text(detail).font(.system(size: 12.5)).foregroundStyle(WovenPalette.mutedForeground)
                    .multilineTextAlignment(.center).frame(maxWidth: 420)
            }
            Button("Open Bot Settings", action: onOpenSettings).buttonStyle(SettingsQuietButtonStyle())
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var name: String { bots?.displayName ?? "that machine" }

    private var title: String {
        guard let bots, bots.hostMachine != nil else { return "This bot's machine isn't connected" }
        switch bots.state {
        case .off: return "Bots are off"
        case .starting: return "Starting bots…"
        case .ready: return "Connecting…"
        case .unreachable: return "\(name) is unavailable"
        case .failed: return "Bots could not start"
        case .transferring: return "Moving bots…"
        }
    }

    private var detail: String? {
        guard let bots, bots.hostMachine != nil else { return "Choose where bots run in Settings → Bots, then try again." }
        if bots.state == .off { return "Turn them on in Settings → Bots." }
        return bots.message
    }
}

/// What a pane waits on to show a message the Library chose.
struct BotPendingJump: Equatable {
    let target: BotMessageTarget?
    let loading: Bool
}
