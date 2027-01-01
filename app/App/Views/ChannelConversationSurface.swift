import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// Where a failed reply's fix lives: provider sign-ins and keys, or the channel's model settings.
struct ChannelIssueActions {
    var openConnections: () -> Void = {}
    var openSettings: () -> Void = {}
}

extension EnvironmentValues {
    @Entry var channelIssueActions = ChannelIssueActions()
}

/// The fixes for a failed reply: sign in (Subscriptions & API Keys) or change the model (Channel settings).
struct ChannelIssueButtons: View {
    enum Issue { case signIn, limit }
    let issue: Issue
    @Environment(\.channelIssueActions) private var actions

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

/// Where each channel panel opens a link, with the main chat or thread it was
/// clicked in: a panel can show both. One action for each that calls the newest
/// pass's, as `ChatPanelLinkActions` does.
@MainActor final class ChannelLinkActions {
    private struct Key: Hashable {
        let panelID: ChatPanelID
        let target: ChannelTarget
    }
    private var open: [ChatPanelID: (URL, ChannelTarget) -> OpenURLAction.Result] = [:]
    private var actions: [Key: OpenURLAction] = [:]

    func update(_ panelID: ChatPanelID, _ open: @escaping (URL, ChannelTarget) -> OpenURLAction.Result) {
        self.open[panelID] = open
    }

    func action(for panelID: ChatPanelID, in target: ChannelTarget) -> OpenURLAction {
        let key = Key(panelID: panelID, target: target)
        if let action = actions[key] { return action }
        // SwiftUI calls it on the main thread.
        let action = OpenURLAction { [weak self] url in
            MainActor.assumeIsolated { self?.open[panelID]?(url, target) ?? .systemAction }
        }
        actions[key] = action
        return action
    }

    /// Lets go of the closures, which hold the surface that holds this box.
    func forget() { open = [:] }
}

/// A channel's main chat or thread in a chat panel, from the channel's machine.
struct ChannelConversationSurface: View {
    @Bindable var channels: ChannelsStore
    let panelID: ChatPanelID
    let target: ChannelTarget
    /// The window's active panel, whose chats are read as they show.
    let isActive: Bool
    /// The open tabs of `target`'s chat alone.
    let context: WorkspaceVisibleContext?
    let headerInsets: ChannelHeaderInsets
    let focusGeneration: Int?
    let startsComposerCollapsed: Bool
    let showsClosePanel: Bool
    let showsAddPanel: Bool
    let linkActions: ChannelLinkActions
    let onActivate: () -> Void
    let onClosePanel: () -> Void
    let onAddPanel: () -> Void
    let onRoute: (ChannelTarget) -> Void
    let onOpenSettings: () -> Void
    var onOpenConnections: () -> Void = {}
    /// This machine's Profiles page, where a channel's model changes; Channel settings when unset.
    var onOpenProfiles: (() -> Void)?

    private var channel: ChannelSummary? { channels.channels.first { $0.id == target.channelID } }

    var body: some View {
        Group {
            if channels.isLive(target.channelID) || channels.isReadingSaved(target.channelID) || (channel == nil && channels.hasLoadedChannels) {
                content
            } else {
                unavailable
            }
        }
        .simultaneousGesture(TapGesture().onEnded { onActivate() })
        .environment(\.channelIssueActions, ChannelIssueActions(openConnections: onOpenConnections,
                                                        openSettings: onOpenProfiles ?? onOpenSettings))
        // A provider connected in Settings, or by another client, ends first-run setup here.
        .task(id: target.channelID) { await channels.refreshOnboarding() }
    }

    @ViewBuilder private var content: some View {
            if channels.onboarding?.needed == true {
                ZStack {
                    ChannelOnboardingView(channels: channels, onOpenConnections: onOpenConnections)
                    controls
                }
            } else if let channel {
                ChannelConversationWorkspace(
                    channels: channels,
                    panelID: panelID,
                    channel: channel,
                    target: target,
                    isActive: isActive,
                    context: context,
                    headerInsets: headerInsets,
                    focusGeneration: focusGeneration,
                    startsComposerCollapsed: startsComposerCollapsed,
                    showsClosePanel: showsClosePanel,
                    showsAddPanel: showsAddPanel,
                    linkActions: linkActions,
                    onActivate: onActivate,
                    onClosePanel: onClosePanel,
                    onAddPanel: onAddPanel,
                    onRoute: onRoute
                )
            } else if channels.hasLoadedChannels {
                ZStack {
                    ConversationEmptyState(icon: .bot, title: "This channel was deleted",
                        detail: "Restore it from Settings → Channels, or choose another channel.")
                    controls
                }
            } else {
                unavailable
            }
    }

    private var unavailable: some View {
        ZStack {
            ChannelsUnavailableView(channels: channels, machineID: channels.machineID(of: target.channelID), onOpenSettings: onOpenSettings)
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

/// A thread beside its main chat: where the split starts and how far the divider moves.
enum ChannelThreadSplit {
    static let wideWidth: CGFloat = 760
    static let minimumThreadWidth: CGFloat = 340
    static let minimumMainWidth: CGFloat = 360

    static func clamped(_ width: CGFloat, available: CGFloat) -> CGFloat {
        max(minimumThreadWidth, min(available - minimumMainWidth, width))
    }
}

/// The divider between a main chat and the thread beside it.
struct ChannelThreadResizer: View {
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
                            let start = dragStartWidth ?? ChannelThreadSplit.clamped(threadWidth, available: available)
                            dragStartWidth = start
                            threadWidth = ChannelThreadSplit.clamped(start - value.translation.width, available: available)
                        }
                        .onEnded { _ in dragStartWidth = nil })
            }
            .accessibilityElement()
            .accessibilityLabel("Resize thread pane")
            .accessibilityValue("\(Int(ChannelThreadSplit.clamped(threadWidth, available: available))) points")
            .accessibilityAdjustableAction { direction in
                let step: CGFloat = direction == .increment ? 24 : -24
                threadWidth = ChannelThreadSplit.clamped(threadWidth + step, available: available)
            }
    }
}

/// Marks a main chat read while it shows beside a thread in the active panel.
/// The panel's own target, the thread, is marked by `WorkspaceView` as a chat is.
struct MarksChannelChatRead: ViewModifier {
    let channels: ChannelsStore
    let target: ChannelTarget
    let active: Bool

    func body(content: Content) -> some View {
        content
            .onAppear { if active { channels.markRead(target) } }
            .onChange(of: active) { _, active in if active { channels.markRead(target) } }
            // A reply that arrives while it shows is seen as it arrives.
            .onChange(of: channels.isUnread(target)) { _, unread in if unread, active { channels.markRead(target) } }
    }
}

/// The main chat and, on wide panels, a thread beside it. Narrow panels show one at a time.
private struct ChannelConversationWorkspace: View {
    @Bindable var channels: ChannelsStore
    let panelID: ChatPanelID
    let channel: ChannelSummary
    let target: ChannelTarget
    let isActive: Bool
    let context: WorkspaceVisibleContext?
    let headerInsets: ChannelHeaderInsets
    let focusGeneration: Int?
    let startsComposerCollapsed: Bool
    let showsClosePanel: Bool
    let showsAddPanel: Bool
    let linkActions: ChannelLinkActions
    let onActivate: () -> Void
    let onClosePanel: () -> Void
    let onAddPanel: () -> Void
    let onRoute: (ChannelTarget) -> Void
    @State private var threadWidth: CGFloat = 440

    var body: some View {
        GeometryReader { geometry in
            let wide = geometry.size.width >= ChannelThreadSplit.wideWidth
            let split = target.conversationID != nil && target.showsThreadBesideMain && wide
            HStack(spacing: 0) {
                if split {
                    pane(conversationID: nil, insets: ChannelHeaderInsets(left: headerInsets.left, right: 0),
                         showsClose: showsClosePanel, showsAdd: false)
                        .modifier(MarksChannelChatRead(channels: channels, target: ChannelTarget(machineID: channel.machineID, channelID: channel.id),
                                                   active: isActive))
                    ChannelThreadResizer(threadWidth: $threadWidth, available: geometry.size.width)
                }
                // One view, beside the main chat or alone: the reader keeps
                // their place in the thread when the panel gets too narrow for both.
                if target.conversationID != nil {
                    threadPane(wide: wide, split: split, insets: ChannelHeaderInsets(left: split ? 0 : headerInsets.left, right: headerInsets.right),
                               showsClose: !split && showsClosePanel, showsAdd: showsAddPanel)
                        .frame(width: split ? ChannelThreadSplit.clamped(threadWidth, available: geometry.size.width) : nil)
                } else {
                    pane(conversationID: nil, insets: headerInsets, showsClose: showsClosePanel, showsAdd: showsAddPanel)
                }
            }
        }
    }

    private func pane(conversationID: Int?, insets: ChannelHeaderInsets, showsClose: Bool, showsAdd: Bool,
                      actions: [ChannelPaneAction] = []) -> some View {
        let chat = target.pane(conversationID)
        return ChannelConversationPane(
            channels: channels,
            channel: channel,
            controller: channels.conversation(channelID: channel.id, conversationID: conversationID),
            // The tabs on screen are the panel's chat's, never those of the main chat beside it.
            context: chat == target ? context : nil,
            headerInsets: insets,
            headerActions: actions,
            focusGeneration: focusGeneration,
            startsComposerCollapsed: startsComposerCollapsed,
            showsClosePanel: showsClose,
            showsAddPanel: showsAdd,
            onActivate: onActivate,
            onClosePanel: onClosePanel,
            onAddPanel: onAddPanel,
            onOpenThread: { onRoute(ChannelTarget(machineID: channel.machineID, channelID: channel.id, conversationID: $0, showsThreadBesideMain: true)) }
        )
        .environment(\.openURL, linkActions.action(for: panelID, in: chat))
        .environment(\.documentPreviewSource, .channel(panelID, panel: target, pane: chat))
        .id(ChannelConversationKey(machineID: channel.machineID, channelID: channel.id, conversationID: conversationID))
    }

    private func threadPane(wide: Bool, split: Bool, insets: ChannelHeaderInsets, showsClose: Bool, showsAdd: Bool) -> some View {
        let conversationID = target.conversationID
        var actions: [ChannelPaneAction] = []
        if wide {
            actions.append(ChannelPaneAction(glyph: split ? .maximize : .columns,
                title: split ? "Expand thread" : "Show beside Main") {
                onRoute(ChannelTarget(machineID: channel.machineID, channelID: channel.id, conversationID: conversationID, showsThreadBesideMain: !split))
            })
        }
        actions.append(ChannelPaneAction(glyph: .close, title: "Back to Main") {
            onRoute(ChannelTarget(machineID: channel.machineID, channelID: channel.id))
        })
        return pane(conversationID: conversationID, insets: insets, showsClose: showsClose, showsAdd: showsAdd, actions: actions)
    }
}

struct ChannelPaneAction: Identifiable {
    let glyph: LucideGlyph
    let title: String
    let action: () -> Void
    var id: String { title }
}

/// Room for native controls floating over the header at the window's edges.
struct ChannelHeaderInsets: Equatable {
    var left: CGFloat
    var right: CGFloat
}

private struct ChannelConversationPane: View {
    /// The window of recent messages rendered at once, like a regular chat's message page.
    private static let messagePage = 12
    /// Leave enough of the title to identify the chat beside the message column.
    private static let minimumTitleMargin: CGFloat = 96

    @Bindable var channels: ChannelsStore
    let channel: ChannelSummary
    let controller: ChannelChatStore
    let context: WorkspaceVisibleContext?
    let headerInsets: ChannelHeaderInsets
    let headerActions: [ChannelPaneAction]
    let focusGeneration: Int?
    let startsComposerCollapsed: Bool
    let showsClosePanel: Bool
    let showsAddPanel: Bool
    let onActivate: () -> Void
    let onClosePanel: () -> Void
    let onAddPanel: () -> Void
    let onOpenThread: (Int) -> Void

    @Environment(\.wovenTheme) private var theme
    @State private var copyScope = UUID()
    @State private var attached: ChannelChatStore?
    @State private var following = true
    /// The newest content is out of view or behind the composer stack.
    @State private var endObscured = false
    @State private var isUserScrolling = false
    @State private var firstShownID: ChannelTurn.ID?
    @State private var expanded: Set<ChannelTurn.ID> = []
    @State private var nearHistoryStart = false
    @State private var rowBand = ConversationRowBand()
    @State private var position = ScrollPosition()
    @State private var anchor = ChannelHistoryAnchor()
    @State private var heldID: ChannelTurn.ID?
    @State private var bottomStackHeight: CGFloat = 0
    @State private var composerCollapseOverride: Bool?
    /// Counts this pane's citations: each puts the typing focus in its own
    /// composer, not in that of the chat beside it in the same panel.
    @State private var citeFocusRequest = 0
    @State private var dismissedStatus: String?
    /// The message the Library asked to show, marked for a moment.
    @State private var highlightedID: Int?
    /// What the composer is choosing to attach: a note or another chat.
    @State private var attachmentPicker: AttachmentPickerKind?
    @Environment(\.workspaceApplicationModel) private var model
    private var capturePreview = DocumentPreviewAction()

    private var key: ChannelConversationKey { controller.key }
    private var threads: [ChannelThread] { channels.threads(for: channel.id) }
    private var thread: ChannelThread? { threads.first { $0.conversationId == controller.viewedID } }
    private var isThread: Bool { controller.isThread }
    private var fromThread: Bool { thread.map { $0.parentConversationId != controller.mainID } ?? false }
    private var entries: [ChannelDisplayEntry] { controller.visibleEntries }
    private var state: ChannelConversationState { controller.state }
    private var isEmpty: Bool { !controller.hasEarlier && entries.isEmpty && state.pending.isEmpty && !state.running && state.streaming == nil }
    private var isNewThread: Bool { key.conversationID != nil && isEmpty }
    private var startingMessage: ChannelDisplayEntry? {
        guard isThread else { return nil }
        return controller.origin ?? thread.flatMap { thread in state.entries.first { $0.id == thread.forkedAt } }
    }

    /// Threads hang off the message they were forked from, like replies.
    private func replies(to entry: ChannelDisplayEntry) -> [ChannelThread] {
        threads.filter { candidate in
            (candidate.parentConversationId == controller.viewedID || candidate.parentConversationId == entry.conversationId)
                && candidate.forkedAt == entry.id && candidate.conversationId != controller.viewedID
        }
    }

    var body: some View {
        GeometryReader { pane in
            let margin = max(ConversationMetrics.sideInset, (pane.size.width - ConversationMetrics.column) / 2)
            // Where the title would cover messages, let it scroll away in the first row's inset.
            let floatingTitle = margin - headerInsets.left >= Self.minimumTitleMargin
            ZStack(alignment: .bottom) {
                transcript(height: pane.size.height, scrollingTitleInset: floatingTitle ? nil : max(margin, headerInsets.right))
                    .environment(\.conversationCopyScope, copyScope)
                bottomStack
            }
            .overlay(alignment: .topLeading) {
                if floatingTitle {
                    title.frame(width: margin, alignment: .leading)
                }
            }
            .overlay(alignment: .topTrailing) {
                controls.frame(width: margin, alignment: .trailing)
            }
        }
        .environment(\.startedSessionNoun, "session")
        .background(theme.palette.workspace)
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

    private func statusKey(_ status: ChannelSummary.ModelStatus) -> String? {
        "\(channel.id):\(status.kind):\(status.at ?? 0)"
    }

    // MARK: Header

    private var title: some View {
        HStack(spacing: 8) {
            Text(isThread ? (thread?.label ?? "Untitled thread") : channel.name)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(isThread && thread?.title?.isEmpty != false ? WovenPalette.mutedForeground : WovenPalette.foreground)
                .lineLimit(1)
            if isThread {
                Text(fromThread ? "in a thread" : "in \(channel.name)")
                    .font(.system(size: 12))
                    .foregroundStyle(WovenPalette.mutedForeground)
                    .lineLimit(1)
            }
        }
        .padding(.leading, 16 + headerInsets.left)
        .padding(.trailing, ConversationMetrics.rowGap)
        .frame(height: WovenMetrics.floatingControlSize)
        .padding(.top, WovenMetrics.floatingControlInset)
        .allowsHitTesting(false)
    }

    private var controls: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: ConversationMetrics.rowGap) { headerButtons(compact: false) }
                .padding(.trailing, 10 + headerInsets.right)
            // In a narrow margin, stack the buttons below any workspace controls.
            VStack(spacing: 0) { headerButtons(compact: true) }
                .frame(width: ConversationMetrics.sideInset)
                .padding(.top, headerInsets.right > 0 ? WovenMetrics.floatingControlSize : 0)
        }
        .padding(.top, WovenMetrics.floatingControlInset)
    }

    @ViewBuilder private func headerButtons(compact: Bool) -> some View {
        if let profile = channel.profileName, !profile.isEmpty {
            ChannelProfileSwitcher(channels: channels, channel: channel, compact: compact)
                .frame(height: WovenMetrics.floatingControlSize)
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
            .frame(height: WovenMetrics.floatingControlSize)
        }
    }

    // MARK: Transcript

    private func transcript(height: CGFloat, scrollingTitleInset: CGFloat?) -> some View {
        ScrollView {
            VStack(spacing: 0) {
                if let startingMessage {
                    ChannelThreadOrigin(entry: startingMessage, fileRow: fileRow(for: startingMessage))
                        .padding(.bottom, 20)
                }
                VStack(spacing: 0) { transcriptContent }
                    .coordinateSpace(.named("channel-history"))
                Color.clear
                    .frame(height: bottomClearance)
                    .background(ConversationReadingPlace(follows: { following }) { y in
                        guard !isUserScrolling else { return }
                        position.scrollTo(y: y)
                    })
            }
            .frame(maxWidth: ConversationMetrics.column)
            .frame(maxWidth: .infinity)
            .padding(.horizontal, ConversationMetrics.sideInset)
            .padding(.top, ConversationMetrics.topInset)
            .overlay(alignment: .topLeading) {
                if let scrollingTitleInset {
                    title.padding(.trailing, scrollingTitleInset)
                }
            }
            .coordinateSpace(.named("channel-content"))
            .frame(minHeight: height, alignment: .top)
            .conversationCiting(owner: controller, perform: cite)
        }
        .scrollIndicators(.never)
        // Opening or selecting something is the reader taking over: the
        // newest reply no longer pulls the view down.
        .environment(\.conversationTranscriptInteraction, ConversationTranscriptInteraction { following = false })
        .defaultScrollAnchor(isNewThread ? .top : .bottom, for: .initialOffset)
        .defaultScrollAnchor(.top, for: .sizeChanges)
        .scrollPosition($position)
        .onScrollGeometryChange(for: Bool.self, of: ConversationHistoryLoader.nearTop) { _, near in
            nearHistoryStart = near
        }
        .onScrollGeometryChange(for: CGFloat.self) { $0.contentOffset.y + $0.contentInsets.top } action: { _, offset in
            anchor.offset = offset
        }
        .onScrollPhaseChange { _, phase in
            isUserScrolling = phase == .interacting || phase == .tracking || phase == .decelerating
            if isUserScrolling, targetsMessage { channels.pendingMessage = nil }
        }
        .onScrollGeometryChange(for: ConversationGeometry.self) { geometry in
            ConversationGeometry(geometry)
        } action: { old, new in
            if new.isObscured != endObscured { endObscured = new.isObscured }
            let resized = old.contentHeight != new.contentHeight || old.viewportHeight != new.viewportHeight
            if isNewThread {
                // A new thread opens at the top, with its starting message in view.
            } else if resized, following, !isUserScrolling {
                jumpToEnd()
            } else if !resized || isUserScrolling {
                // Any movement of the reader's own decides whether the newest reply stays in view.
                following = new.isAtLiveEdge
            }
        }
        .onChange(of: entries.last?.id, initial: true) { _, _ in
            // Pin a row, not a count. New replies must not push the row
            // the reader is looking at off the top of the window.
            if !controller.loading { firstShownID = shownTurns.first?.id }
        }
        .onChange(of: controller.loading) { _, loading in
            heldID = nil
            firstShownID = loading ? nil : controller.turns.suffix(Self.messagePage).first?.id
            guard !loading, following, !isNewThread else { return }
            jumpToEnd()
        }
        // A conversation already loaded opens at its newest message, too.
        .onAppear {
            guard !controller.loading, following, !isNewThread else { return }
            jumpToEnd()
        }
        .conversationEdges(stackHeight: bottomStackHeight, jumpLabel: following || !endObscured ? nil : "Latest reply") {
            following = true
            jumpToEnd()
        }
        .task(id: ChannelPendingJump(target: channels.pendingMessage, loading: controller.loading)) {
            await showPendingMessage()
        }
        .simultaneousGesture(TapGesture().onEnded { onActivate() })
    }

    /// Stop as soon as the page spans the target, even if the entry was
    /// hidden. User input or another Library target cancels the jump.
    private func showPendingMessage() async {
        guard targetsMessage, let target = channels.pendingMessage, !controller.loading else { return }
        defer { if channels.pendingMessage == target { channels.pendingMessage = nil } }
        guard let id = controller.shownID(of: target) else { return }
        while entries.first.map({ $0.id > id }) ?? true, controller.hasEarlier, !Task.isCancelled {
            guard await controller.loadEarlier() else { break }
        }
        guard !Task.isCancelled else { return }
        let turns = controller.turns
        guard let index = turns.firstIndex(where: { turn in
            turn.messages.contains { $0.id == id } || turn.commentary.contains { $0.id == id }
        }) else { return }
        if turns[index].commentary.contains(where: { $0.id == id }) { expanded.insert(turns[index].id) }
        following = false
        heldID = nil
        if index < shownTurns.startIndex { firstShownID = turns[index].id }
        anchor.jump = id
        highlightedID = id
        try? await Task.sleep(for: .seconds(2))
        if highlightedID == id {
            highlightedID = nil
            anchor.jump = nil
        }
    }

    private func jumpToEnd() {
        Task { @MainActor in
            await Task.yield()
            guard following, !isUserScrolling else { return }
            heldID = nil
            position.scrollTo(edge: .bottom)
        }
    }

    private var shownTurns: ArraySlice<ChannelTurn> {
        ChannelTurn.shown(controller.turns, from: firstShownID, newest: Self.messagePage)
    }

    private func prependEarlier() async -> ConversationHistoryLoader.Step {
        let shown = shownTurns
        if shown.startIndex == 0 {
            let loaded = await controller.loadEarlier()
            guard !Task.isCancelled, !controller.loading else { return .stopped }
            guard loaded else { return controller.hasEarlier ? .failed : .stopped }
        }
        let turns = controller.turns
        // A report's row goes as its session's card loads: hold the next row instead.
        guard let index = ChannelTurn.firstLeft(of: shown, in: turns) else {
            firstShownID = turns.suffix(Self.messagePage).first?.id
            return .advanced
        }
        if !following || isUserScrolling {
            following = false
            // Its top starts immediately below the fixed-height loader.
            heldID = turns[index].id
            anchor.top = ConversationHistoryLoader.height
        }
        firstShownID = turns[max(0, index - Self.messagePage)].id
        return .advanced
    }

    @ViewBuilder private var transcriptContent: some View {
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
                title: isThread ? "New thread" : "Say hello to \(channel.name)",
                detail: isThread ? "It picks up from the message you chose." : "This is its main conversation. Start a thread from any message."
            )
        } else {
            let shown = shownTurns
            let reports = ChannelDisplayEntry.reports(entries)
            if shown.startIndex > 0 || controller.hasEarlier {
                ConversationHistoryLoader(nearTop: nearHistoryStart && !controller.loading && !targetsMessage,
                                          load: prependEarlier)
            }
            VStack(spacing: ConversationMetrics.turnGap) {
                ChannelHistoryRows(turns: shown, band: rowBand, heldID: heldID, highlightedID: highlightedID, moved: { id, top in
                    guard id == heldID, !following else { return }
                    let delta = top - anchor.top
                    anchor.top = top
                    if abs(delta) >= 0.5 { position.scrollTo(y: max(0, anchor.offset + delta)) }
                }) { turn in
                    ChannelTurnView(turn: turn, expanded: $expanded) { entry in
                        ChannelMessageRow(
                            entry: entry,
                            replies: replies(to: entry),
                            reports: reports,
                            canStartThread: controller.isReady,
                            onStartThread: { startThread(from: entry) },
                            onOpenThread: onOpenThread,
                            fileRow: fileRow(for: entry)
                        )
                        .background(entry.id == highlightedID ? theme.palette.themeWhisper : Color.clear,
                                    in: RoundedRectangle(cornerRadius: WovenMetrics.controlRadius, style: .continuous))
                        .background {
                            // Rows standing in for a measured stretch can split
                            // while jumping. Use the actual target's layout once.
                            if entry.id == highlightedID {
                                Color.clear.onGeometryChange(for: CGFloat.self) {
                                    $0.frame(in: .named("channel-content")).minY
                                } action: { top in
                                    guard anchor.jump == entry.id else { return }
                                    anchor.jump = nil
                                    position.scrollTo(y: max(0, top - ConversationMetrics.topInset))
                                }
                            }
                        }
                    }
                }
                ForEach(state.pending) { item in
                    ChannelPendingMessage(message: item)
                }
                if !state.pending.isEmpty && !state.running && state.streaming == nil {
                    ChannelPendingWork()
                }
            }
        }
    }

    /// The files a reply's paths name, when they are on this Mac: with no row, nothing in it looks clickable.
    private func fileRow(for entry: ChannelDisplayEntry) -> ConversationFileRow? {
        guard entry.namesFiles(of: channel.machineID, on: channels.thisMachineID) else { return nil }
        return ConversationFileRow(messageID: "\(channel.id):\(entry.id)") {
            try ConversationFileRow.localFile($0, isOnThisMac: true)
        }
    }

    private var targetsMessage: Bool {
        channels.pendingMessage?.channelID == key.channelID && channels.pendingMessage?.conversationID == controller.viewedID
    }

    private func startThread(from entry: ChannelDisplayEntry) {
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
            if let status = channel.modelStatus, let statusKey = statusKey(status), statusKey != dismissedStatus {
                ChannelModelStatusBanner(text: ChannelModelStatusText(status: status, channelName: channel.name),
                                         showsFixes: status.kind == .paused || status.kind == .fallback) { dismissedStatus = statusKey }
                    .frame(maxWidth: ConversationMetrics.column)
            }
            // A failed reply already shows its error on the message itself.
            if let error = controller.error, error != entries.last?.error {
                ChannelDismissibleError(text: error) { controller.error = nil }
                    .frame(maxWidth: ConversationMetrics.column)
            }
            if let conversationID = controller.viewedID {
                ConversationSubagentOverview(parent: .channelChat(ChannelChatKey(channelID: channel.id, conversationID: conversationID)))
                    .frame(maxWidth: ConversationMetrics.column)
            }
            ChannelSecretCard(channels: channels, controller: controller)
                .conversationCoverSnapshot()
            if let goal = state.goal {
                ConversationGoalControls(objective: goal) { try await controller.setGoal(nil) }
                    .disabled(!controller.isReady)
                    .conversationCoverSnapshot()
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
        let drafts = channels.drafts
        return Binding(get: { drafts[key].text }, set: { drafts[key].text = $0 })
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
        let placeholder = !ready ? (channels.isReadingSaved(channel.id) ? "\(channels.displayName(of: channel.machineID)) is unavailable" : "Connecting…")
            : isThread ? "Reply in thread…" : "Message \(channel.name)…"
        // `/goal` only sets the goal: no message goes, and nothing is shared.
        let unsent = channels.drafts[key]
        let setsGoal = AgentMessageInput(text: ConversationCitation.message(unsent.text, citing: unsent.citations),
                                         attachments: unsent.attachments).goal != nil
        return ConversationComposer(
            placeholder: placeholder,
            draft: draftBinding,
            attachedNoteTitle: setsGoal ? nil : context?.sharedLabel,
            attachments: channels.drafts[key].attachments,
            citations: channels.drafts[key].citations,
            onChangeCitation: changeCitation,
            agentTools: nil,
            sessionID: nil,
            supportsGoals: true,
            showsSessionControls: false,
            showsPermissionControl: false,
            sessionMetadataLoading: false,
            sessionMetadata: nil,
            sessionControlsDisabled: true,
            sendDisabled: !ready || controller.sending,
            startsCollapsed: startsComposerCollapsed,
            collapseOverride: $composerCollapseOverride,
            focusRequestGeneration: focusGeneration,
            ownFocusRequest: citeFocusRequest,
            onActivate: onActivate,
            onSelectModel: nil,
            onSelectThinking: nil,
            onSelectPermission: nil,
            onAttachmentAction: { action in
                onActivate()
                switch action {
                case .upload: chooseFiles()
                case .note: attachmentPicker = .note
                case .conversation: attachmentPicker = .conversation
                }
            },
            onRemoveAttachment: { id in channels.drafts[key].attachments.removeAll { $0.id == id } },
            onOpenAttachment: openDraftFile,
            onDropFiles: attach,
            onCommandNavigation: { _ in false },
            onSend: send,
            onStop: stopAction,
            onEscapeKey: escapeAction
        )
        .environment(\.conversationTaskProgress, channels.interaction(for: key) == nil ? controller.taskProgress : nil)
        .channelReferencePicker($attachmentPicker) { reference in
            do { try channels.drafts[key].attachments.attach(.reference(reference)) } catch { controller.error = error.localizedDescription }
        }
    }

    private func openDraftFile(_ file: AgentFileAttachmentDraft) {
        let controller = controller
        let openPreview = capturePreview()
        Task {
            do {
                try await ChannelMessageFile.open(digest: file.contentHash, name: file.fileName, model: model, preview: openPreview)
            } catch { controller.error = error.localizedDescription }
        }
    }

    /// Adds text cited from a reply to this conversation's next message, and
    /// puts the typing focus in its composer for anything to say with it.
    private func cite(_ citation: ConversationCitation) {
        onActivate()
        channels.drafts[key].citations.append(citation)
        citeFocusRequest += 1
    }

    /// Puts an edited citation in the place of the one with its id, or with none removes it.
    private func changeCitation(_ id: String, to edited: ConversationCitation?) {
        guard let index = channels.drafts[key].citations.firstIndex(where: { $0.id == id }) else { return }
        if let edited {
            channels.drafts[key].citations[index] = edited
        } else {
            channels.drafts[key].citations.remove(at: index)
        }
    }

    private func chooseFiles() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.begin { response in
            guard response == .OK else { return }
            _ = attach(panel.urls)
        }
    }

    private func attach(_ urls: [URL]) -> Bool {
        let drafts = channels.drafts
        let key = key
        let controller = controller
        let server = channels.library
        Task {
            do {
                for attachment in try await MessageAttachmentStaging.stage(urls, server: server) {
                    try drafts[key].attachments.attach(attachment)
                }
                controller.error = nil
            } catch {
                controller.error = error.localizedDescription
            }
            ComposerPasteboardAttachments.releaseTemporaryAttachments(urls)
        }
        return true
    }

    private func send() {
        let draft = channels.drafts[key]
        let text = ConversationCitation.message(draft.text, citing: draft.citations).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty || !draft.attachments.isEmpty, controller.isReady, !controller.sending else { return }
        following = true
        // Cleared on the way out so typing keeps working; put back if the server refuses it.
        channels.drafts[key] = ChannelDraftStore.Draft()
        let drafts = channels.drafts
        let key = key
        Task {
            let sent = await controller.send(text: text, attachments: draft.attachments, context: context?.promptContext)
            if !sent {
                var restored = drafts[key]
                restored.text = [draft.text, restored.text].filter { !$0.isEmpty }.joined(separator: "\n")
                restored.attachments = draft.attachments + restored.attachments
                restored.citations = draft.citations + restored.citations
                drafts[key] = restored
            }
        }
    }

    private func stop() {
        Task { await controller.stop() }
    }
}

/// Geometry is sampled during scrolling without invalidating the pane.
private final class ChannelHistoryAnchor {
    var offset: CGFloat = 0
    var top: CGFloat = 0
    var jump: Int?
}

/// The same measured stand-ins as a regular chat. Only this view observes
/// changes to the band as the reader scrolls through a long channel.
private struct ChannelHistoryRows<Content: View>: View {
    let turns: ArraySlice<ChannelTurn>
    let band: ConversationRowBand
    let heldID: ChannelTurn.ID?
    let highlightedID: Int?
    let moved: (ChannelTurn.ID, CGFloat) -> Void
    let content: (ChannelTurn) -> Content
    @Environment(\.conversationTranscriptInteraction) private var interaction

    private struct Row: Identifiable {
        let turn: ChannelTurn
        let id: String

        init(_ turn: ChannelTurn) {
            self.turn = turn
            switch turn.id {
            case .user(let id): self.id = "user:\(id)"
            case .working(let id): self.id = "working:\(id)"
            case .reply(let id): self.id = "reply:\(id)"
            case .published(let id): self.id = "published:\(id)"
            }
        }
    }

    var body: some View {
        let _ = band.chatInteraction = interaction
        let _ = band.passes
        // A pane has its own band, reset when it changes conversation.
        let pieces = band.pieces(turns.map(Row.init), of: "channel", gap: { _ in ConversationMetrics.turnGap }) { row in
            let turn = row.turn
            return turn.id == heldID || turn.isRunning
                || turn.messages.contains { $0.isPublication || $0.id == highlightedID }
                || (highlightedID != nil && turn.commentary.contains { $0.id == highlightedID })
        }
        VStack(spacing: 0) {
            ForEach(pieces) { piece in
                switch piece {
                case .standIn(_, let height):
                    Color.clear.frame(height: height)
                case .row(let row):
                    content(row.turn)
                        .environment(\.conversationTranscriptInteraction, band.interaction(in: row.id))
                        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height in
                            band.measured(row.id, height: height)
                        }
                        .background {
                            if row.turn.id == heldID {
                                Color.clear.onGeometryChange(for: CGFloat.self) {
                                    $0.frame(in: .named("channel-history")).minY
                                } action: { moved(row.turn.id, $0) }
                            }
                        }
                        .padding(.top, row.turn.id == turns.first?.id ? 0 : ConversationMetrics.turnGap)
                }
            }
        }
        .onGeometryChange(for: ClosedRange<CGFloat>.self) { geometry in
            let rect = geometry.bounds(of: .scrollView) ?? .zero
            return ((rect.minY / 64).rounded(.down) * 64)...((rect.maxY / 64).rounded(.up) * 64)
        } action: { band.shows($0) }
    }
}

private struct ChannelMessageRow: View {
    let entry: ChannelDisplayEntry
    let replies: [ChannelThread]
    let reports: [String: ChannelMessageSender]
    let canStartThread: Bool
    let onStartThread: () -> Void
    let onOpenThread: (Int) -> Void
    /// The files its text links to, as chips under it; nil when they are not on this Mac.
    let fileRow: ConversationFileRow?
    @Environment(\.conversationCopyScope) private var copyScope

    private var visualReplyOnly: Bool { entry.text.isEmpty && !entry.visualReplies.isEmpty && entry.attachments.isEmpty && entry.error == nil }

    var body: some View {
        // A session's report is a line of its own, not a bubble.
        let trailing = entry.isUser && entry.sender?.report == nil
        ConversationMessageRowLayout(trailing: trailing) {
            VStack(alignment: trailing ? .trailing : .leading, spacing: ConversationMetrics.labelGap) {
                if let sender = entry.sender { ChannelSenderHeader(sender: sender) }
                if entry.isUser {
                    if !entry.text.isEmpty || !entry.attachments.isEmpty {
                        ChannelUserMessage(text: entry.text, files: entry.attachments)
                    }
                } else if !entry.text.isEmpty {
                    ConversationResponse(content: entry.text, isStreaming: false, isCut: entry.isStopped || entry.error != nil,
                                         showsCopyButton: false, style: entry.isCommentary ? .commentary : .reply,
                                         fileRow: fileRow)
                        // Its Cite button reaches over what follows, and takes the press there.
                        .zIndex(1)
                }
                // The files the channel handed back with `send_file`.
                if !entry.isUser, !entry.attachments.isEmpty {
                    ConversationHandedFiles(files: entry.attachments)
                }
                ForEach(entry.visualReplies, id: \.id) { reply in
                    ConversationHTMLRenderView(reference: reply)
                }
                ForEach(entry.sessions, id: \.self) { ConversationSubagentNotice(notice: $0, reports: reports) }
                if let error = entry.error {
                    InlineError(text: error)
                    if entry.needsSignIn { ChannelIssueButtons(issue: .signIn) }
                    else if entry.hitLimit { ChannelIssueButtons(issue: .limit) }
                }
                if !replies.isEmpty {
                    ChannelThreadReplies(replies: replies, onOpen: onOpenThread)
                }
                if !entry.isSessionsOnly {
                    ConversationMessageActions(
                        text: visualReplyOnly ? nil : entry.copyText,
                        createdAt: entry.createdAt,
                        startThread: canStartThread && !visualReplyOnly ? onStartThread : nil
                    )
                    .environment(\.conversationCopyLead, MessageRow.copyLead(visualReplyOnly ? visualKeys : []))
                }
            }
            .frame(maxWidth: trailing ? nil : .infinity, alignment: trailing ? .trailing : .leading)
        }
        .fixedSize(horizontal: false, vertical: true)
        .conversationMessageHover()
    }

    private var visualKeys: [String] {
        entry.visualReplies.map { ConversationVisualReplyText.key(scope: copyScope, item: $0.id) }
    }
}

private struct ChannelThreadReplies: View {
    let replies: [ChannelThread]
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

private struct ChannelThreadOrigin: View {
    let entry: ChannelDisplayEntry
    let fileRow: ConversationFileRow?
    @Environment(\.wovenTheme) private var theme

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Started from")
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(WovenPalette.mutedForeground)
            if let sender = entry.sender { ChannelSenderHeader(sender: sender) }
            if !entry.text.isEmpty {
                if entry.isUser {
                    Text(entry.text)
                        .font(.system(size: 13))
                        .textSelection(.enabled)
                } else {
                    ConversationResponse(content: entry.text, isStreaming: false, showsCopyButton: false, fileRow: fileRow)
                }
            }
            if !entry.attachments.isEmpty { ConversationHandedFiles(files: entry.attachments) }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .background(theme.palette.themeWhisper, in: RoundedRectangle(cornerRadius: WovenMetrics.cardRadius, style: .continuous))
    }
}

struct ChannelModelStatusBanner: View {
    @Environment(\.wovenTheme) private var theme
    let text: ChannelModelStatusText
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
                if showsFixes { ChannelIssueButtons(issue: .limit).padding(.top, 4) }
            }
            Spacer(minLength: 8)
            Button("Dismiss", action: onDismiss)
                .buttonStyle(SettingsQuietButtonStyle())
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(tint.opacity(0.08))
        .background(theme.palette.workspace)
        .clipShape(RoundedRectangle(cornerRadius: WovenMetrics.controlRadius, style: .continuous))
        .conversationCoverSnapshot(radius: WovenMetrics.controlRadius)
        .accessibilityElement(children: .contain)
    }
}

struct ChannelDismissibleError: View {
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

struct ChannelsUnavailableView: View {
    let channels: ChannelsStore
    /// The channel's machine, when it is known.
    let machineID: String?
    let onOpenSettings: () -> Void

    private var state: ChannelsState? { machineID.map(channels.state(of:)) }

    var body: some View {
        VStack(spacing: 10) {
            if state == .starting || state == .ready {
                ProgressView().controlSize(.small)
            } else {
                LucideIcon(glyph: .bot, size: 20)
            }
            Text(title).font(.system(size: 15, weight: .semibold))
            if let detail {
                Text(detail).font(.system(size: 12.5)).foregroundStyle(WovenPalette.mutedForeground)
                    .multilineTextAlignment(.center).frame(maxWidth: 420)
            }
            Button("Open Channel Settings", action: onOpenSettings).buttonStyle(SettingsQuietButtonStyle())
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var title: String {
        guard let machineID, let state else { return "This channel's machine isn't connected" }
        switch state {
        case .off: return "Channels are off"
        case .starting: return "Starting channels…"
        case .ready: return "Connecting…"
        case .unreachable: return "\(channels.displayName(of: machineID)) is unavailable"
        case .failed: return "Channels could not start"
        }
    }

    private var detail: String? { machineID.flatMap(channels.message(of:)) }
}

/// What a pane waits on to show a message the Library chose.
struct ChannelPendingJump: Equatable {
    let target: ChannelMessageTarget?
    let loading: Bool
}
