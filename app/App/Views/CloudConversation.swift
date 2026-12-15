import AppKit
import os
import SwiftUI
import WovenProtocol

/// A chat panel's draft: its text as the panel was made with it, which draws
/// the composer again when it changes, and where it is read and written. Not
/// a binding the view holds itself: SwiftUI takes a view's own binding as
/// changed whenever its panel passes over it, and draws the whole transcript
/// again.
struct ConversationDraft {
    let text: String
    let binding: Binding<String>
}

private struct ConversationMessageRow: Identifiable {
    let message: WorkspaceMessageRecord
    let layout: ConversationMessageLayout.Row
    var id: String { layout.id }
}

struct CloudConversation: View {
    /// Not the preview closure itself: a view that reads a closure from its
    /// environment is drawn again on every pass of its panel, as if it changed.
    @Environment(\.chatPanelWindowActions) private var panelWindow
    @Environment(\.chatPanelPresence) private var panelPresence
    @Environment(\.wovenTheme) private var theme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Bindable var model: ApplicationModel
    let agent: WorkspaceAgent?
    let conversation: WorkspaceConversationRecord?
    /// The agent of a chat being started: it shows as a new chat until its first view arrives.
    var startingAgent: WorkspaceAgent? = nil
    /// The folder a chat being started is started in, which its composer shows until it exists.
    var startingFolderID: String? = nil
    /// The panel's new chat, shown while it has no chat.
    var newChat: NewChatPresentation? = nil
    /// The machine and harness whose options the new chat, or a harness
    /// picked for the chat's next message, is waiting for.
    @State private var newChatOptionsLoading: String?
    let attachedNoteTitle: String?
    /// The panel's draft, where it lives.
    let draft: ConversationDraft
    let attachments: [AgentMessageAttachmentDraft]
    /// Text cited from the chat's replies, waiting for the next message.
    var citations: [ConversationCitation] = []
    let pendingSend: PendingSend?
    private var sendInProgress: Bool { pendingSend != nil }

    /// The live item can beat the request's reply. Replace the preview
    /// on arrival, even when two consecutive messages have identical text.
    private var preview: PendingSend? {
        guard let pending = pendingSend ?? session?.acceptedSend,
              pending.shouldShow(in: session) else { return nil }
        return pending
    }
    let startsComposerCollapsed: Bool
    let showsClosePanel: Bool
    let showsAddPanel: Bool
    let focusRequestGeneration: Int?
    /// The panel debug requests that act on one chat (`send:`, `status:`) go to.
    var isActivePanel = true
    let onActivatePanel: () -> Void
    let onClosePanel: () -> Void
    let onAddPanel: () -> Void
    let onSend: () -> Void
    let onAttachmentAction: (ComposerAttachmentAction) -> Void
    let onRemoveAttachment: (String) -> Void
    var onCite: (ConversationCitation) -> Void = { _ in }
    /// Edits the citation with an id, or with none removes it.
    var onChangeCitation: (String, ConversationCitation?) -> Void = { _, _ in }
    let onDropFiles: ([URL]) -> Bool
    let onCommandNavigation: (ComposerNavigationDirection) -> Bool
    @State private var scrollState = ConversationScrollState()
    @State private var transcriptOwnsScroll = false
    /// Older rows are being paged in, or are settling under the held row.
    @State private var isPrependingHistory = false
    /// The row that keeps its place on screen while older rows are laid out above it.
    @State private var heldRowID: String?
    @State private var hold = HeldRowPosition()
    /// The history loader at the top while it is on screen.
    @State private var visibleLoaderID: String?
    /// Counts chat changes, so a page-in begun in one chat never acts in another.
    @State private var historyGeneration = 0
    /// The first row drawn, and the chat it is in: rows above it are held but
    /// not drawn until the reader scrolls up to them. Until it is set, the
    /// newest few rows are drawn (`firstRows`), so opening a chat draws what
    /// fills the window and not every row it holds. Setting it draws again.
    private var firstDrawn: (chatID: String, rowID: String)? {
        get {
            _ = firstDrawnChanges
            return firstDrawnRow.value
        }
        nonmutating set {
            // Pinning the row already first draws nothing again.
            guard firstDrawnRow.value?.chatID != newValue?.chatID || firstDrawnRow.value?.rowID != newValue?.rowID else { return }
            firstDrawnRow.value = newValue
            firstDrawnChanges &+= 1
        }
    }
    /// Kept in a box: pinning the row that is already first draws nothing again.
    @State private var firstDrawnRow = FirstDrawnRow()
    @State private var firstDrawnChanges = 0
    @State private var scrollPosition = ScrollPosition(idType: String.self)
    /// The scroll view `scrollPosition` was set for.
    @State private var scrollPositionOwner: TranscriptIdentity?
    @State private var composerCollapseOverride: Bool?
    @State private var bottomStackHeight: CGFloat = 0
    /// The transcript's visible height, the least its content takes.
    @State private var viewportHeight: CGFloat = 0
    /// This transcript's own scope for Copy reading its visual replies.
    @State private var copyScope = UUID()
    /// Rows lie below what shows (measured; it never changes whether the transcript follows).
    @State private var hasContentBelow = false
    /// Raw scroll measurements, read in callbacks and never observed: a value
    /// that changes with every scroll tick must not rebuild the transcript.
    @State private var measured = TranscriptMeasurements()
    /// Whether the reader is scrolling. Their scroll starting or ending draws
    /// the chat again only where it is read: the rows' hit-testing, and
    /// following, while the transcript follows the end.
    @State private var scrollActivity = TranscriptScrollActivity()
    /// Counts put-back requests that have waited for the layout that queued
    /// them to end; each runs against whatever the transcript is then.
    @State private var endRepairs = 0
    @State private var libraryHighlightID: String?
    @State private var attachmentOpenError: String?
    @State private var choosingProject = false
    @State private var projectSelectionError: String?
    /// A move from the composer waiting on the person's answer.
    @State private var moveQuestion: ComposerMoveQuestion?
    /// What the rows and the transcript's views ask this chat to do; one
    /// object for the view's life, its actions set again on every pass.
    @State private var rowActions = ConversationRowActions()
    /// Which rows are drawn: those near what shows, and the rest stand in.
    @State private var rowBand = ConversationRowBand()

    /// The open chat's live state; nil before a chat is chosen.
    private var session: SessionStore? {
        conversation.map { model.sessions.session(for: $0.id) }
    }

    /// Archived, or its owner is unreachable: saved items show, controls are off.
    private var isReadOnly: Bool {
        conversation?.isArchived != false || session?.isOwnerReachable != true || session?.isNativeSessionGone == true
    }

    private var interaction: SessionInteraction? {
        guard conversation?.isArchived == false else { return nil }
        return session?.interactions.first
    }

    @ViewBuilder var body: some View {
        let actions = refreshedRowActions()
        let preview = self.preview
        let held = heldRows
        let rows = drawnRows(of: held)
        let hasRowsAbove = rows.count < held.count
        let showsLoader = session?.hasOlderMessages == true || hasRowsAbove
        // Where the first drawn row starts in the transcript: below its inset and the loader.
        // A subagent's chat opens with the rule naming its parent.
        let parentID = showsLoader ? nil : conversation?.parentID
        let rowsTop = ConversationMetrics.topInset + (showsLoader ? 1 + ConversationMetrics.turnGap : 0)
            + (parentID == nil ? 0 : ConversationSubagentOrigin.height + ConversationMetrics.turnGap)
        ZStack(alignment: .bottom) {
            ScrollViewReader { proxy in
                ScrollView {
                    // This is the paged message window, not the full history.
                    // Native text changes height while it streams; lazy height
                    // estimates can strand the bottom anchor in blank space
                    // before those rows are measured.
                    VStack(spacing: 0) {
                        if preview != nil && held.isEmpty {
                            // The first message takes the place of the empty chat.
                            EmptyView()
                        } else if let startingAgent, session?.hasLoaded != true {
                            newChatEmptyState(runtimeKind: startingAgent.runtimeKind)
                        } else if conversation == nil, let newChat {
                            newChatEmptyState(runtimeKind: newChat.runtimeKind, name: newChat.harnessName)
                        } else if conversation == nil {
                            ConversationEmptyState(
                                icon: .messageSquare,
                                title: agent.map { "New conversation with \(agentDisplayName($0))" } ?? "Choose a conversation",
                                detail: agent == nil
                                    ? "Choose New chat to select an agent, or open an existing conversation."
                                    : "Choose a conversation from All projects."
                            )
                        } else if session?.hasLoaded != true {
                            // Its first view has not arrived: nothing yet, then the chat whole.
                            Color.clear.frame(height: 1)
                        } else if held.isEmpty {
                            if let runtimeKind = conversation?.runtimeKind {
                                newChatEmptyState(runtimeKind: runtimeKind)
                            } else {
                                ConversationEmptyState(
                                    icon: agent.map { agentIconGlyph($0) } ?? .messageSquare,
                                    title: conversation?.title ?? "Conversation",
                                    detail: "This conversation has no messages yet."
                                )
                            }
                        } else {
                            if showsLoader, let oldestRowID = rows.first?.id {
                                let loaderID = historyLoaderID(oldestRowID: oldestRowID)
                                Color.clear
                                    .frame(height: 1)
                                    .padding(.bottom, ConversationMetrics.turnGap)
                                    .id(loaderID)
                                    .accessibilityIdentifier("conversation-history-loader")
                                    .onScrollVisibilityChange(threshold: 0.01) { visible in
                                        if visible { visibleLoaderID = loaderID }
                                        else if visibleLoaderID == loaderID { visibleLoaderID = nil }
                                        // Eager layout must not eagerly fetch history.
                                        guard visible else { return }
                                        Task { @MainActor in
                                            await prependOlderMessages()
                                        }
                                    }
                            }
                            if let parentID {
                                ConversationSubagentOrigin(parentID: parentID)
                                    .padding(.bottom, ConversationMetrics.turnGap)
                            }
                            if let session, let firstRowID = rows.first?.id {
                                // The rows, drawn again only when what they show changes: a
                                // keystroke in the composer, another panel becoming active or
                                // the window's passes leave them as they are.
                                ConversationTranscriptRows(
                                    session: session,
                                    firstRowID: firstRowID,
                                    offersContinue: conversation?.isArchived == false,
                                    heldRowID: heldRowID,
                                    highlightedRowID: libraryHighlightID,
                                    highlight: theme.palette.themeWhisper,
                                    actions: actions,
                                    band: rowBand
                                )
                                .equatable()
                            }
                        }
                        if let preview {
                            PendingTurn(pending: preview)
                                .padding(.top, held.isEmpty ? 0 : ConversationMetrics.turnGap)
                        }
                        Color.clear
                            .frame(height: bottomScrollClearance)
                            // Which scroll view and window are this transcript's, for the reader's input.
                            .background(ConversationScrollViewReader { scrollView in
                                measured.scrollView = scrollView
                                #if DEBUG
                                DebugBenchmark.shared.transcriptScrollView(chatID: conversation?.id, scrollView)
                                #endif
                            })
                            .id(chatEndID)
                    }
                    #if DEBUG
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { _ in
                        DebugBenchmark.shared.transcriptDrew(chatID: conversation?.id, loaded: session?.hasLoaded == true,
                                                             rows: rows.count)
                        DebugBenchmark.shared.transcriptScrollView(chatID: conversation?.id, measured.scrollView)
                    }
                    #endif
                    .coordinateSpace(.named(Self.contentSpace))
                    .frame(maxWidth: ConversationMetrics.column)
                    .frame(maxWidth: .infinity)
                    .padding(.horizontal, ConversationMetrics.sideInset)
                    .padding(.top, ConversationMetrics.topInset)
                    // Never shorter than the viewport: the transcript first
                    // growing past the window then keeps the bottom through
                    // the size-change anchor in the same pass, as any later
                    // growth does, instead of a scroll after the layout.
                    .frame(minHeight: viewportHeight, alignment: .top)
                    .scrollTargetLayout()
                    // While the reader scrolls, the rows take no pointer: rows moving
                    // under a resting pointer would otherwise be hit-tested for hover
                    // on every frame. When the scroll ends, hover comes back where the
                    // pointer is.
                    .modifier(TranscriptScrollHitTesting(activity: scrollActivity))
                }
                // Each chat gets its own scroll view, which opens at the bottom
                // in its first layout; reusing one would lay the new chat out
                // at the old offset and move it a turn later.
                .id(transcriptIdentity)
                .scrollIndicators(.never)
                .task(id: [model.navigation.libraryMessageTarget?.id, conversation?.id]) {
                    await scrollToLibraryMessage(using: proxy)
                }
                .debugRequest("scroll-top") {
                    transcriptOwnsScroll = true
                    scrollState.setNearBottom(false)
                    // The very top, with the transcript's inset above the first row.
                    scroll { $0.scrollTo(edge: .top) }
                }
                // `scroll-end` goes to the end as Latest reply does, and follows it again.
                .debugRequest("scroll-end") {
                    takeOverScrolling()
                    transcriptOwnsScroll = false
                    scrollState.setNearBottom(true)
                    scrollToEnd()
                }
                // `work:open` and `work:fold` open or fold the work of every turn, as
                // its header does.
                .debugCommand("work:") { action in
                    guard let session else { return }
                    for run in session.runs {
                        let running = run.status == .running
                        session.transcriptState.setExpanded(
                            ConversationTranscriptState.disclosureKey(runID: run.id, itemID: running ? "turn:running" : "turn"),
                            action == "open")
                    }
                }
                // `send:TEXT` sends TEXT from this chat's composer, or the new chat's.
                .debugCommand("send:") { text in
                    // Only the active panel's chat, and only if it is still that chat.
                    guard isActivePanel, conversation != nil || newChat != nil else { return }
                    let target = conversation?.id
                    draft.binding.wrappedValue = text
                    Task { @MainActor in
                        await Task.yield()
                        // This view's values are those it had: only its presence says whether it still shows.
                        guard panelPresence?.isShown != false, isActivePanel, conversation?.id == target else { return }
                        sendFromComposer()
                    }
                }
                // `harness:RAW` picks harness RAW for this chat's next message, as its model menu does.
                .debugCommand("harness:") { raw in
                    guard isActivePanel, let session, conversation != nil else { return }
                    session.pick(RuntimeKind(rawValue: raw.trimmingCharacters(in: .whitespaces)))
                }
                // `choose:model=ID`, `choose:thinking=ID`, `choose:speed=ID` or `choose:permission=ID`
                // chooses as the composer's menus do, in this chat or the new chat.
                .debugCommand("choose:") { value in
                    guard isActivePanel else { return }
                    let parts = value.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
                    guard parts.count == 2 else { return }
                    let change = switch parts[0] {
                    case "model": SessionSettingsChange(model: parts[1])
                    case "thinking": SessionSettingsChange(thinking: parts[1])
                    case "speed": SessionSettingsChange(speed: parts[1])
                    default: SessionSettingsChange(permission: parts[1])
                    }
                    if conversation != nil { choose(change) } else { newChat?.onChange(change) }
                }
                // `stop` stops this chat's running turn, as the composer's stop button does.
                .debugRequest("stop") {
                    guard isActivePanel, let session, session.isRunning else { return }
                    Task { await session.stop() }
                }
                // `status:PATH` writes whether this chat's turn is still running.
                .debugCommand("status:") { path in
                    guard isActivePanel else { return }
                    let running = session?.isRunning == true
                    // How far the end is below what shows, and whether the transcript follows it.
                    let text = "{\"chat\":\"\(conversation?.id ?? "")\",\"running\":\(running)," +
                        "\"endDistance\":\(Int(measured.endDistance)),\"following\":\(followsBottom)}"
                    try? text.write(toFile: path.trimmingCharacters(in: .whitespaces), atomically: true, encoding: .utf8)
                }
                // `scroll-y:POINTS` sets the offset, as a reader scrolling away would.
                .debugCommand("scroll-y:") { value in
                    guard let y = Double(value.trimmingCharacters(in: .whitespaces)) else { return }
                    transcriptOwnsScroll = true
                    scrollState.setNearBottom(false)
                    scroll { $0.scrollTo(y: y) }
                }
                // The same two closures on every pass, so the views reading
                // them are not drawn again for it; each calls this pass's action.
                .environment(\.conversationTranscriptInteraction,
                             ConversationTranscriptInteraction(owner: actions, perform: actions.forwardedInteraction))
                .environment(\.conversationActivityDetails,
                             ConversationActivityLoader(owner: actions, load: actions.forwardedActivityDetails))
                // Only a chat that can take a message offers to cite its replies in one.
                .environment(\.conversationCite, conversation?.isArchived == false
                             ? ConversationCiteAction(owner: actions, perform: actions.forwardedCite) : nil)
                .defaultScrollAnchor(.bottom, for: .initialOffset)
                // Following the latest reply, growth keeps the bottom in place
                // in the same layout pass; a later scroll would show each
                // chunk below the edge for a frame and then jump.
                .defaultScrollAnchor(followsBottom ? .bottom : .top, for: .sizeChanges)
                // Away from the live edge, what the reader sees stays put when
                // something above or below it opens, folds or grows.
                .scrollPosition(transcriptPosition, anchor: followsBottom ? .bottom : .top)
                .onScrollPhaseChange { _, phase, context in
                    let wasScrolling = isUserScrolling
                    isUserScrolling = phase == .interacting || phase == .tracking || phase == .decelerating
                    let end = TranscriptEnd(context.geometry)
                    if isUserScrolling, !wasScrolling {
                        measured.readerScrollStart = end.offset
                        // The reader's scroll outranks a pending Library jump;
                        // a page-in they scrolled to keeps holding their row.
                        measured.scrollGeneration += 1
                    } else if wasScrolling, !isUserScrolling, end.offset != measured.readerScrollStart {
                        // Where the reader's own scroll stopped decides whether
                        // the latest reply stays in view; a tap that moved
                        // nothing decides nothing.
                        readerMoved(to: end)
                    } else if wasScrolling, !isUserScrolling {
                        // A touch that moved nothing leaves following as it was,
                        // and the end it may have kept from being put back.
                        restoreEndAfterLayout()
                    }
                }
                .onChange(of: endRepairs) { repairEnd() }
                .onScrollGeometryChange(for: TranscriptEnd.self) { geometry in
                    TranscriptEnd(geometry)
                } action: { before, after in
                    endChanged(from: before, to: after)
                }
                .onScrollGeometryChange(for: CGFloat.self) { $0.containerSize.height } action: { _, height in
                    viewportHeight = height
                }
                // What shows, in steps, for which rows are drawn.
                .onScrollGeometryChange(for: ClosedRange<CGFloat>.self) { geometry in
                    let step: CGFloat = 64
                    let rect = geometry.visibleRect
                    return ((rect.minY / step).rounded(.down) * step)...((rect.maxY / step).rounded(.up) * step)
                } action: { _, visible in
                    rowBand.shows((visible.lowerBound - rowsTop)...(visible.upperBound - rowsTop))
                }
                // Back from paging history, a library jump or a reader's
                // scroll, still following: make up for anything missed meanwhile.
                .onScrollGeometryChange(for: CGFloat.self) { geometry in
                    // The offset as `scrollTo(y:)` takes it.
                    geometry.contentOffset.y + geometry.contentInsets.top
                } action: { _, offset in
                    scrolled(to: offset)
                }
                .onAppear { ConversationReaderInput.start() }
                .onDisappear { ConversationReaderInput.stop() }
                .onChange(of: conversation?.id, initial: true) { _, conversationID in
                    conversationChanged(to: conversationID)
                }
                .onChange(of: transcriptIdentity, initial: true) { _, identity in measured.shown = identity }
                // Once the newest rows are drawn, the first of them stays the
                // first drawn as rows arrive below it.
                .task(id: [transcriptIdentity.conversationID, rows.first?.id]) {
                    guard let chatID = conversation?.id, let first = rows.first?.id,
                          firstDrawn?.chatID != chatID || !held.contains(where: { $0.id == firstDrawn?.rowID }) else { return }
                    // The row already first: pinned without drawing again.
                    firstDrawnRow.value = (chatID, first)
                }
                #if DEBUG
                .onReceive(NotificationCenter.default.publisher(for: DebugBenchmark.drawAllRows)) { _ in
                    // Only the chats that show: a hidden one drawing every row would be measured too.
                    guard panelPresence?.isShown != false else { return }
                    if let chatID = conversation?.id, let first = held.first?.id { firstDrawn = (chatID, first) }
                }
                #endif
                .conversationEdges(stackHeight: bottomStackHeight,
                                   jumpLabel: !scrollState.isNearBottom && hasContentBelow && conversation != nil
                                       ? "Latest reply" : nil) {
                    takeOverScrolling()
                    transcriptOwnsScroll = false
                    scrollState.setNearBottom(true)
                    scrollToEnd()
                }
            }
            .simultaneousGesture(TapGesture().onEnded(onActivatePanel))

            bottomStack
                .frame(maxWidth: .infinity)
                .padding(.horizontal, ConversationMetrics.sideInset)
                .conversationPanelControls { leadingPanelControl } trailing: { trailingPanelControl }
                .background(ConversationReaderCover())
                .padding(.top, 8)
                .onGeometryChange(for: CGFloat.self) { geometry in
                    geometry.size.height
                } action: { height in
                    bottomStackHeight = max(0, height)
                }
                .padding(.bottom, ConversationBottomOverlayLayout.bottomOffset)
        }
        .background(theme.palette.workspace)
        // The row actions hold this view, whose state holds them: let them go
        // while it is not shown, and set them again when it shows.
        .onAppear {
            rowActions.reinstate()
            _ = refreshedRowActions()
            #if DEBUG
            DebugBenchmark.shared.transcriptAppeared(true)
            #endif
        }
        .onDisappear {
            rowActions.retire()
            #if DEBUG
            DebugBenchmark.shared.transcriptAppeared(false)
            #endif
        }
        // The chat's store lasts as long as this view, shown or kept hidden.
        .task(id: conversation?.id) {
            guard let id = conversation?.id else { return }
            await model.sessions.hold(id)
        }
        .environment(\.conversationCopyScope, copyScope)
        .environment(\.conversationTranscriptState, session?.transcriptState)
        .environment(\.conversationFolder, sessionFolder)
        .environment(\.conversationTaskProgress, interaction == nil ? session?.taskProgress : nil)
        .onChange(of: interaction?.id) { _, _ in session?.transcriptState.tasksExpanded = false }
        .alert("Could not open attachment", isPresented: Binding(
            get: { attachmentOpenError != nil },
            set: { if !$0 { attachmentOpenError = nil } }
        )) {
            Button("OK", role: .cancel) { attachmentOpenError = nil }
        } message: {
            Text(attachmentOpenError ?? "")
        }
    }

    /// `rowActions`, set to act for the chat as it is in this pass, unless
    /// the view is not shown.
    private func refreshedRowActions() -> ConversationRowActions {
        let actions = rowActions
        guard !actions.isRetired else { return actions }
        actions.openAttachment = { attachment in openAttachment(attachment) }
        // Nothing of this view: a file dragged out finishes resolving after its
        // panel has closed (`retire` keeps it). A reply's file is a path on the
        // machine its session ran on, so it opens only from a session on this Mac.
        let isOnThisMac = conversation.map { $0.machineID == model.machines.thisMachine?.id } ?? false
        actions.resolveFile = { _, source in try ConversationFileRow.localFile(source, isOnThisMac: isOnThisMac) }
        actions.continueSession = { Task { await session?.continueSession() } }
        actions.transcriptInteraction = {
            transcriptOwnsScroll = true
            // Pin where the reader is now, so what they opened or chose
            // stays where it is while it changes size.
            scroll { $0.scrollTo(y: hold.offset) }
            scrollState.setNearBottom(false)
        }
        actions.heldRowMoved = { top in heldRowMoved(to: top) }
        actions.cite = { citation in onCite(citation) }
        actions.activityDetails = { runID, activityID in
            guard let session else { return nil }
            return try await session.activityDetails(runID: runID, activityID: activityID)
        }
        return actions
    }

    // MARK: Bottom stack

    private var bottomStack: some View {
        VStack(spacing: 8) {
            if conversation?.isArchived == true {
                VStack(alignment: .leading, spacing: 4) {
                    Label("Archived History", systemImage: "archivebox")
                        .font(.system(size: 12, weight: .semibold))
                    Text("This chat is readable but cannot be resumed. Start a new chat to continue.")
                        .font(.system(size: 11.5))
                        .foregroundStyle(WovenPalette.mutedForeground)
                }
                .frame(maxWidth: ConversationMetrics.column, alignment: .leading)
                .accessibilityElement(children: .combine)
            }
            if let error = session?.error {
                InlineError(text: error)
                    .frame(maxWidth: ConversationMetrics.column)
            }
            if let interaction, let session {
                SessionInteractionCard(interaction: interaction, submit: { values in
                    await session.submitSecret(interaction.id, values: values)
                }) { response in
                    Task { await session.answer(interaction.id, with: response) }
                }
                .disabled(!session.isOwnerReachable)
                .conversationCoverSnapshot()
                .id(interaction.id)
            }
            // The transcript's column, so the composer and the messages share
            // edges; the panel buttons sit in the margins beside it.
            VStack(spacing: 8) {
                notices
                composer
            }
            .frame(maxWidth: ConversationMetrics.column)
            .animation(
                reduceMotion ? nil : .easeOut(duration: 0.15),
                value: composerCollapseOverride ?? startsComposerCollapsed
            )
        }
    }

    @ViewBuilder
    private var leadingPanelControl: some View {
        if showsClosePanel {
            PanelControlButton(
                glyph: .panelRightOpen,
                accessibilityLabel: "Remove panel",
                help: "Remove panel",
                action: onClosePanel
            )
        }
    }

    @ViewBuilder
    private var trailingPanelControl: some View {
        if showsAddPanel {
            PanelControlButton(
                glyph: .panelLeftOpen,
                accessibilityLabel: "Add panel",
                help: "Add panel",
                action: onAddPanel
            )
        }
    }

    @ViewBuilder
    private var notices: some View {
        if let conversation, !conversation.isArchived { ConversationSubagentOverview(parentID: conversation.id) }
        if let conversation, !conversation.isArchived { ConversationPullRequestStrip(sessionID: conversation.id) }
        if let conversation, !conversation.isArchived, session?.isOwnerDisconnected == true {
            // Its saved history shows; controls return when its owner reconnects,
            // or once it moves to a device that is connected.
            MacAccessNotice(message: "\(model.machines.machine(id: conversation.machineID)?.name ?? "Its machine") is not connected. Woven Matter reconnects automatically, or choose another device below to go on there.",
                openSettings: nil)
                .accessibilityIdentifier("remote-conversation-offline")
        }
        if let conversation, !conversation.isArchived, conversation.runtimeKind == .defaultAgent,
           session?.settings?.selectableModels.isEmpty == true, session?.optionsLoading != true {
            Button {
                model.navigation.pendingDefaultAgentSettingsScope =
                    model.connections.settings.machines[conversation.machineID] == nil ? "global" : conversation.machineID
            } label: {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text("No models configured for Pi Durable. Go to settings to complete setup.")
                        .font(.system(size: 12.5, weight: .regular))
                        .foregroundStyle(WovenPalette.mutedForeground)
                        .multilineTextAlignment(.leading)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                    Image(systemName: "arrow.right")
                        .font(.system(size: 11, weight: .regular))
                        .foregroundStyle(WovenPalette.mutedForeground)
                        .accessibilityHidden(true)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.vertical, 6)
            }
            .buttonStyle(SettingsQuietButtonStyle(horizontalPadding: 12, minimumHeight: 32))
            .background(theme.palette.themeWhisper,
                in: RoundedRectangle(cornerRadius: WovenMetrics.controlRadius, style: .continuous))
            .background(theme.palette.surface,
                in: RoundedRectangle(cornerRadius: WovenMetrics.controlRadius, style: .continuous))
            .help("Open Pi Durable settings")
        }
        if let conversation, !conversation.isArchived, let session, let pick = session.harnessPick {
            HarnessHandoffPendingRow(
                from: session.currentRuntime.map { runtime in session.settings?.stamp(runtime) ?? RuntimeStamp(runtime: runtime) },
                to: session.pickedSettings(machineID: conversation.machineID, in: model.settings)?.stamp(pick.runtime)
                    ?? RuntimeStamp(runtime: pick.runtime),
                onCancel: { session.harnessPick = nil })
        }
        if let conversation, !conversation.isArchived, WorkspaceGoal.supports(conversation.runtimeKind),
           let session, session.goal != nil {
            ConversationGoalControls(session: session)
                .disabled(!session.isOwnerReachable)
        }
    }

    @ViewBuilder private var composer: some View {
        if conversation == nil, startingAgent == nil, let newChat {
            newChatComposer(newChat)
        } else {
            chatComposer
        }
    }

    /// A new chat's composer: everything it will start with, any of it
    /// changed here, until its first Send starts it.
    private func newChatComposer(_ newChat: NewChatPresentation) -> some View {
        ConversationComposer(
            placeholder: "Message \(newChat.harnessName)…",
            draft: draft.binding,
            attachedNoteTitle: attachedNoteTitle,
            attachments: attachments,
            agentTools: model.agentTools,
            sessionID: nil,
            supportsGoals: newChat.runtimeKind.map { WorkspaceGoal.supports($0) } ?? false,
            showsSessionControls: true,
            showsPermissionControl: newChat.runtimeKind?.offersPermissions == true,
            // Its harness is asked on its machine for what it offers when that is not known yet.
            sessionMetadataLoading: newChatOptionsLoading == Self.optionsKey(newChat),
            sessionMetadata: newChat.settings,
            harnessLogo: newChat.runtimeKind.map(HarnessLogo.init(runtimeKind:)),
            sessionControlsDisabled: sendInProgress,
            sendDisabled: sendInProgress,
            startsCollapsed: startsComposerCollapsed,
            collapseOverride: $composerCollapseOverride,
            focusRequestGeneration: focusRequestGeneration,
            onActivate: onActivatePanel,
            onSelectModel: { newChat.onChange(SessionSettingsChange(model: $0)) },
            onSelectThinking: { newChat.onChange(SessionSettingsChange(thinking: $0)) },
            onSelectPermission: { newChat.onChange(SessionSettingsChange(permission: $0)) },
            onSelectSpeed: { newChat.onChange(SessionSettingsChange(speed: $0)) },
            onAttachmentAction: onAttachmentAction,
            onRemoveAttachment: onRemoveAttachment,
            onOpenAttachment: { file in
                openAttachment(contentHash: file.contentHash, fileName: file.fileName, mimeType: file.mimeType)
            },
            onDropFiles: onDropFiles,
            onCommandNavigation: onCommandNavigation,
            onSend: { sendFromComposer() },
            projectLabel: newChat.projectName ?? "No project",
            projectChoices: newChat.projectChoices,
            selectedProjectID: newChat.projectID,
            projectSelectionDisabled: sendInProgress,
            deviceLabel: newChat.deviceName,
            devices: newChat.devices,
            selectedDeviceID: newChat.draft.machineID,
            deviceSelectionDisabled: sendInProgress || newChat.devices.count < 2,
            deviceFixedHelp: newChat.devices.count < 2 ? "No other device to choose" : "The device is fixed after the first message.",
            onSelectDevice: newChat.onSelectDevice,
            onSelectProject: newChat.onSelectProject,
            worktree: newChat.worktree,
            worktreeSelectionDisabled: sendInProgress,
            onSelectWorktree: newChat.onSelectWorktree,
            harnesses: newChat.harnesses,
            onSelectHarness: newChat.onSelectHarness,
            newChatTools: newChat.tools
        )
        // Again when any machine reports other options, such as a model server connected meanwhile.
        .task(id: NewChatOptionsKey(chat: Self.optionsKey(newChat),
                                    connected: model.machines.connection(for: newChat.draft.machineID) != nil,
                                    options: model.settings.runtimeOptions[newChat.draft.runtime])) {
            await loadOptions(of: newChat)
        }
        // Again when its device comes online.
        .task(id: [newChat.draft.folderID, model.machines.machine(id: newChat.draft.machineID)?.isOnline.description]) {
            guard let folderID = newChat.draft.folderID else { return }
            await model.workspace.loadFolderRepository(folderID, machineID: newChat.draft.machineID)
        }
    }

    private struct NewChatOptionsKey: Equatable {
        let chat: String
        let connected: Bool
        let options: RuntimeOptions?
    }

    private static func optionsKey(_ newChat: NewChatPresentation) -> String {
        newChat.draft.machineID + " " + newChat.draft.runtime.rawValue
    }

    /// Asks the new chat's machine what its harness offers there.
    private func loadOptions(of newChat: NewChatPresentation) async {
        let key = Self.optionsKey(newChat)
        if newChat.settings?.modelOptions.isEmpty ?? true { newChatOptionsLoading = key }
        await model.settings.followOptions(runtime: newChat.draft.runtime, machineID: newChat.draft.machineID,
                                           machines: model.machines) {
            if newChatOptionsLoading == key { newChatOptionsLoading = nil }
        }
    }

    private var chatComposer: some View {
        // A chat being started shows its controls from the start, with what
        // its owner will start it with, until it exists.
        let starting = conversation == nil ? startingAgent : nil
        // The harness it runs on, as its owner last said.
        let chatRuntime = conversation.map { session?.currentRuntime ?? $0.runtime }
        // Another harness picked for its next message shows in its place, with
        // what that message will take, until the message goes.
        let pick = conversation == nil ? nil : session?.harnessPick
        let runtimeKind = (pick?.runtime ?? chatRuntime).flatMap { AgentRuntimeKind(runtime: $0) } ?? starting?.runtimeKind
        let hasRuntime = conversation?.isArchived != true && runtimeKind != nil
        let settings = if pick != nil, let conversation {
            session?.pickedSettings(machineID: conversation.machineID, in: model.settings)
        } else {
            session?.settings ?? starting.flatMap {
                model.settings.newSessionSettings(runtime: $0.runtimeKind.runtime, machineID: $0.machineID)
            }
        }
        let arriving = model.workspace.isArriving(conversation?.id)
        // A switch waits for the turn, and any question it asks, to end.
        let switchWaits = pick != nil && (session?.isRunning == true || interaction != nil)
        return ConversationComposer(
            placeholder: composerPlaceholder(agent: pick == nil ? agent : nil, runtimeKind: runtimeKind),
            draft: draft.binding,
            attachedNoteTitle: attachedNoteTitle,
            attachments: attachments,
            citations: citations,
            onChangeCitation: onChangeCitation,
            agentTools: hasRuntime ? model.agentTools : nil,
            // A chat whose own tool choice this Mac has not read yet has none to change.
            toolsDisabled: arriving || conversation.map { !model.agentTools.hasPolicy(for: $0.id) } ?? true,
            sessionID: conversation?.id,
            supportsGoals: WorkspaceGoal.supports(runtimeKind),
            showsSessionControls: hasRuntime,
            showsPermissionControl: hasRuntime && runtimeKind?.offersPermissions == true,
            sessionMetadataLoading: hasRuntime && (settings == nil
                || (pick == nil ? session?.optionsLoading == true : newChatOptionsLoading == pickKey)),
            sessionMetadata: hasRuntime ? settings : nil,
            harnessLogo: runtimeKind.map(HarnessLogo.init(runtimeKind:)),
            sessionControlsDisabled: !hasRuntime || (conversation != nil && !canChangeChoices),
            sessionControlsPending: starting != nil,
            sendDisabled: sendInProgress || (conversation != nil && (isReadOnly || !hasRuntime)) || switchWaits,
            startsCollapsed: startsComposerCollapsed,
            collapseOverride: $composerCollapseOverride,
            focusRequestGeneration: focusRequestGeneration,
            onActivate: onActivatePanel,
            onSelectModel: { selection in choose(SessionSettingsChange(model: selection)) },
            onSelectThinking: { selection in choose(SessionSettingsChange(thinking: selection)) },
            onSelectPermission: { selection in choose(SessionSettingsChange(permission: selection)) },
            onSelectSpeed: { selection in updateSettings(SessionSettingsChange(speed: selection)) },
            onAttachmentAction: onAttachmentAction,
            onRemoveAttachment: onRemoveAttachment,
            onOpenAttachment: { file in
                openAttachment(contentHash: file.contentHash, fileName: file.fileName, mimeType: file.mimeType)
            },
            onDropFiles: { urls in
                guard conversation?.isArchived != true else { return false }
                return onDropFiles(urls)
            },
            onCommandNavigation: onCommandNavigation,
            onSend: { sendFromComposer() },
            onStop: session.flatMap { session in
                guard !isReadOnly, session.isRunning else { return nil }
                return { Task { await session.stop() } }
            },
            projectLabel: conversation.map { current in
                model.projectName(ofFolder: current.folderID) ?? "No project"
            } ?? starting.map { _ in model.projectName(ofFolder: startingFolderID) ?? "No project" },
            // The projects it can move to, each on the device it would go to.
            projectChoices: conversation.map { current in
                model.projects.filter { moveDestination(of: current, toProject: $0.id) != nil }
                    .map { ComposerProject(id: $0.id, name: $0.name) }
            } ?? [],
            selectedProjectID: model.workspace.folder(id: conversation?.folderID)?.projectID,
            projectSelectionHelp: "Move this chat to another project",
            // Moved by its owner's server, or, while that is away, taken over
            // by the device it goes to.
            projectSelectionDisabled: movesDisabled,
            projectFixedHelp: "This chat can't move now",
            deviceLabel: deviceLabel,
            devices: conversation.map(moveDevices) ?? [],
            selectedDeviceID: conversation?.machineID ?? startingAgent?.machineID,
            deviceSelectionDisabled: movesDisabled
                || !(conversation.map(moveDevices) ?? []).contains { $0.available && $0.id != conversation?.machineID },
            deviceFixedHelp: "No other device can take this chat now",
            onSelectDevice: { machineID in
                guard let conversation else { return }
                let folderID = model.workspace.project(containing: conversation.folderID)?.current(on: machineID)?.id
                moveChat(conversation, to: machineID, folderID: folderID)
            },
            onSelectProject: { projectID in
                guard let conversation, let destination = moveDestination(of: conversation, toProject: projectID) else { return }
                moveChat(conversation, to: destination.machineID, folderID: destination.folderID)
            },
            // Another harness on its machine can be picked for its next
            // message, which hands the chat's context to it.
            harnesses: conversation.map { current in
                ComposerHarness.list(model.workspace.agents(on: current.machineID), current: pick?.runtime ?? chatRuntime)
            } ?? [],
            onSelectHarness: conversation == nil ? nil : { choice in selectHarness(choice) }
        )
        .disabled(conversation?.isArchived == true)
        .task(id: pickKey) { await loadPickedOptions() }
        .task(id: session?.harnessPick?.question) { await session?.readPickedChoices() }
        .alert(moveQuestion?.question ?? "", isPresented: Binding(
            get: { moveQuestion != nil },
            set: { if !$0 { moveQuestion = nil } }
        ), presenting: moveQuestion) { pending in
            if pending.asksToClone {
                Button("Clone and Move") { answer(pending, clone: true) }
            } else {
                Button("Move and Keep Going") { answer(pending, keepGoing: true) }
                Button("Move and Stop") { answer(pending, keepGoing: false) }
            }
            Button("Cancel", role: .cancel) {}
        }
        .alert("Chat could not be moved", isPresented: Binding(
            get: { projectSelectionError != nil },
            set: { if !$0 { projectSelectionError = nil } }
        )) { Button("OK") { projectSelectionError = nil } } message: {
            Text(projectSelectionError ?? "")
        }
    }

    /// The chat can't move now: it is in Trash, moving or sending, or still arriving here.
    private var movesDisabled: Bool {
        guard let conversation, model.machines.machine(id: conversation.machineID) != nil else { return true }
        return conversation.isArchived || choosingProject || sendInProgress || model.workspace.isArriving(conversation.id)
    }

    /// The devices the chat can run on: its own, and each that is online with
    /// its harness ready. One where its project has no folder takes it into no
    /// project, and says so.
    private func moveDevices(_ conversation: WorkspaceConversationRecord) -> [ComposerDevice] {
        guard model.machines.machine(id: conversation.machineID) != nil,
              let runtime = conversation.runtimeKind else { return [] }
        let project = model.workspace.project(containing: conversation.folderID)
        let machines = model.machines.machines.filter {
            $0.id == conversation.machineID || model.machines.isRuntimeReady(runtime, on: $0.id)
        }
        return (machines.filter(\.isThisMachine) + machines.filter { !$0.isThisMachine }).map { machine in
            let leavesProject = machine.id != conversation.machineID && project != nil && project?.current(on: machine.id) == nil
            return ComposerDevice(id: machine.id, name: leavesProject ? "\(machine.name) (no project)" : machine.name,
                                  available: machine.id != conversation.machineID && model.machines.isRuntimeReady(runtime, on: machine.id))
        }
    }

    /// Where the chat goes in the project `projectID` (nil for none): on its own
    /// device while that is connected, else on this Mac, else on the first
    /// other device online with its harness ready; nil when none can take it.
    private func moveDestination(of conversation: WorkspaceConversationRecord,
                                 toProject projectID: String?) -> (machineID: String, folderID: String?)? {
        guard let runtime = conversation.runtimeKind else { return nil }
        let project = projectID.flatMap { model.workspace.project(id: $0) }
        if projectID != nil, project == nil { return nil }
        let own = model.workspace.isReachable(conversation.machineID) ? [conversation.machineID] : []
        let others = model.machines.machines.filter { $0.id != conversation.machineID && model.machines.isRuntimeReady(runtime, on: $0.id) }
        let candidates = own + (others.filter(\.isThisMachine) + others.filter { !$0.isThisMachine }).map(\.id)
        for machineID in candidates {
            guard let project else { return (machineID, nil) }
            if let folder = project.current(on: machineID) { return (machineID, folder.id) }
        }
        return nil
    }

    /// Moves the chat, asking the person when its server asks whether to clone
    /// its repository there or keep its working agent going.
    private func moveChat(_ conversation: WorkspaceConversationRecord, to machineID: String, folderID: String?,
                          clone: Bool = false, keepGoing: Bool? = nil) {
        guard !choosingProject else { return }
        choosingProject = true
        projectSelectionError = nil
        Task {
            do {
                let moved = try await model.workspace.moveConversation(
                    id: conversation.id, to: machineID, folderID: folderID, clone: clone, keepGoing: keepGoing)
                session?.moved(to: moved.machineID)
            } catch let error as ProtocolError where error.code == .cloneNeeded || error.code == .keepGoingNeeded {
                moveQuestion = ComposerMoveQuestion(
                    conversation: conversation, machineID: machineID, folderID: folderID, clone: clone, keepGoing: keepGoing,
                    question: error.message, asksToClone: error.code == .cloneNeeded)
            } catch {
                projectSelectionError = error.localizedDescription
            }
            choosingProject = false
        }
    }

    private func answer(_ pending: ComposerMoveQuestion, clone: Bool? = nil, keepGoing: Bool? = nil) {
        moveChat(pending.conversation, to: pending.machineID, folderID: pending.folderID,
                 clone: clone ?? pending.clone, keepGoing: keepGoing ?? pending.keepGoing)
    }

    /// The device the chat runs on.
    private var deviceLabel: String? {
        (conversation?.machineID ?? startingAgent?.machineID).flatMap { model.machines.machine(id: $0)?.name }
    }

    /// The chat's choices can be changed: it is not in Trash or gone, and
    /// its owner is connected, though its live view may still be on its way.
    private var canChangeChoices: Bool {
        conversation?.isArchived == false && session?.isNativeSessionGone != true && session?.canChangeChoices == true
    }

    private func updateSettings(_ change: SessionSettingsChange) {
        guard let session, canChangeChoices else { return }
        Task { await session.updateSettings(change) }
    }

    /// A choice in the menus: for the harness picked for the next message
    /// while one is, else for the chat at once.
    private func choose(_ change: SessionSettingsChange) {
        guard let session, session.harnessPick != nil else { return updateSettings(change) }
        if canChangeChoices { session.pick(change) }
    }

    /// Another harness picked waits for the next message; the chat's own
    /// takes the pick back; one not ready opens its settings.
    private func selectHarness(_ choice: ComposerHarness) {
        guard let session, let conversation, canChangeChoices else { return }
        switch choice.state {
        case .available: session.pick(choice.runtimeKind.runtime)
        case .unavailable:
            model.navigation.pendingConnectionsScope =
                SettingsHarnessScope(runtimeKind: choice.runtimeKind, machineID: conversation.machineID).scope
        case .selected: break
        }
    }

    /// The machine and harness picked for the chat's next message.
    private var pickKey: String? {
        guard let conversation, let pick = session?.harnessPick else { return nil }
        return conversation.machineID + " " + pick.runtime.rawValue + (model.machines.connection(for: conversation.machineID) == nil ? " offline" : "")
    }

    /// Asks the chat's machine what the harness picked offers there.
    private func loadPickedOptions() async {
        guard let key = pickKey, let conversation, let pick = session?.harnessPick else { return }
        if session?.pickedSettings(machineID: conversation.machineID, in: model.settings)?.modelOptions.isEmpty ?? true {
            newChatOptionsLoading = key
        }
        await model.settings.followOptions(runtime: pick.runtime, machineID: conversation.machineID, machines: model.machines) {
            if newChatOptionsLoading == key { newChatOptionsLoading = nil }
        }
    }

    private func openAttachment(_ attachment: SessionMessageAttachment) {
        openAttachment(contentHash: attachment.contentHash, fileName: attachment.fileName, mimeType: attachment.mimeType)
    }

    /// Opens a message file, fetched by its content the first time.
    private func openAttachment(contentHash: String?, fileName: String, mimeType: String) {
        guard let contentHash else {
            attachmentOpenError = "This attachment is not available on this Mac."
            return
        }
        Task {
            do {
                let url = try await model.library.attachmentURL(contentHash: contentHash, fileName: fileName, mimeType: mimeType)
                panelWindow?.openDocumentPreview?(url, nil)
            } catch { attachmentOpenError = error.localizedDescription }
        }
    }

    // MARK: Transcript

    /// The reader is at the live edge and nothing else owns the scroll. The
    /// reader scrolling is asked last: away from the end, a scroll starting
    /// or ending is not read here, and draws nothing again.
    private var followsBottom: Bool {
        scrollState.isNearBottom && !transcriptOwnsScroll && !isPrependingHistory
            && model.navigation.libraryMessageTarget?.conversationID != conversation?.id && !isUserScrolling
    }

    private var isUserScrolling: Bool {
        get { scrollActivity.isUserScrolling }
        nonmutating set { if scrollActivity.isUserScrolling != newValue { scrollActivity.isUserScrolling = newValue } }
    }

    private var transcriptIdentity: TranscriptIdentity {
        TranscriptIdentity(conversationID: conversation?.id, hasLoaded: session?.hasLoaded == true)
    }

    /// The position of the scroll view on screen. A new chat's scroll view
    /// starts with none, so a scroll set in the last chat never opens it
    /// away from the bottom. The scroll view writes back each target it
    /// applies, and where the reader's scroll leaves it.
    private var transcriptPosition: Binding<ScrollPosition> {
        let identity = transcriptIdentity
        return Binding(
            get: { scrollPositionOwner == identity ? scrollPosition : ScrollPosition(idType: String.self) },
            set: { position in
                // A scroll view that no longer shows the current transcript writes nothing back.
                guard identity == measured.shown else { return }
                if scrollPosition != position {
                    // A scroll view holding two targets applies them in turn,
                    // each written back over the other, and each write-back
                    // draws the transcript again and hands it both again: the
                    // app hung in that loop, which never left one turn of the
                    // main run loop. Past the most a turn takes, the rest of
                    // the turn's are refused, and the loop ends.
                    guard measured.admitsWriteBack(for: identity.conversationID) else {
                        measured.refused = (identity, position)
                        #if DEBUG
                        DebugBenchmark.shared.scrollWriteRefused()
                        #endif
                        return
                    }
                    scrollPosition = position
                    // What it wrote back since is newer than any refused.
                    measured.refused = nil
                }
                if scrollPositionOwner != identity { scrollPositionOwner = identity }
            })
    }

    /// Sets where the transcript showing now scrolls to. The app's own
    /// targets are set here, never through the binding the scroll view
    /// writes back through, so a write-back refused there never refuses one.
    private func scroll(_ change: (inout ScrollPosition) -> Void) {
        // The app scrolls only the transcript it shows now.
        let identity = transcriptIdentity
        measured.shown = identity
        var position = scrollPositionOwner == identity ? scrollPosition : ScrollPosition(idType: String.self)
        // After a refused write-back, what is stored may be older than what
        // the scroll view last applied, and a target made from it could carry
        // a request it has already handled. Made from the last one it wrote
        // back and asked twice, it is newer than both targets it held. Asked
        // twice is the same as once: every change sets a target outright
        // (an edge, an offset, a row), never one relative to the last.
        if let refused = measured.refused {
            measured.refused = nil
            if refused.identity == identity {
                position = refused.position
                change(&position)
            }
        }
        change(&position)
        if scrollPositionOwner != identity { scrollPositionOwner = identity }
        if scrollPosition != position { scrollPosition = position }
    }

    /// The one way the app puts the view at the end (Latest reply, send,
    /// following): the bottom edge, asked again whenever the end has moved
    /// while following. One request per action: a second scroll target set
    /// inside the update the first one started (as a change of follow intent
    /// used to) left SwiftUI resolving between them forever, and the app
    /// hung. No end row or proxy scroll beside it, and no measured offset,
    /// which chases a lazy stack's estimate of its own height.
    private func scrollToEnd() {
        scroll { $0.scrollTo(edge: .bottom) }
    }

    /// An explicit jump takes over: a Library source jump or a page-in still
    /// positioning the view gives way, and the Library target it replaces is
    /// dropped.
    private func takeOverScrolling() {
        measured.scrollGeneration += 1
        historyGeneration += 1
        isPrependingHistory = false
        releaseHeldRow()
        if model.navigation.libraryMessageTarget?.conversationID == conversation?.id {
            model.navigation.libraryMessageTarget = nil
            libraryHighlightID = nil
        }
    }

    /// What the composer's Send does, and the debug `send:` with it.
    private func sendFromComposer() {
        guard conversation?.isArchived != true else { return }
        takeOverScrolling()
        transcriptOwnsScroll = false
        isUserScrolling = false
        scrollState.setNearBottom(true)
        scrollToEnd()
        onSend()
    }

    private var chatEndID: String {
        "chat-end:\(conversation?.id ?? "none")"
    }

    private var bottomScrollClearance: CGFloat {
        CGFloat(ConversationBottomOverlayLayout.scrollClearance(stackHeight: Double(bottomStackHeight)))
    }

    /// The rows of the messages the chat holds, in order.
    private var heldRows: [ConversationMessageRow] {
        session.map(ConversationTranscriptRows.rows(of:)) ?? []
    }

    private func historyLoaderID(oldestRowID: String) -> String {
        "chat-history:\(conversation?.id ?? "none"):\(oldestRowID)"
    }

    /// The loader the transcript draws now, if it has older rows to draw or page in.
    private var currentLoaderID: String? {
        let held = heldRows
        let drawn = drawnRows(of: held)
        guard session?.hasOlderMessages == true || drawn.count < held.count, let oldest = drawn.first?.id else { return nil }
        return historyLoaderID(oldestRowID: oldest)
    }

    /// The rows drawn: from the first drawn row on, or the newest few
    /// before one is set (or when it is gone). With VoiceOver on, every row
    /// is, so it can reach all of them.
    private func drawnRows(of rows: [ConversationMessageRow]) -> [ConversationMessageRow] {
        if rowBand.drawsEveryRow { return rows }
        if let firstDrawn, firstDrawn.chatID == conversation?.id,
           let index = rows.firstIndex(where: { $0.id == firstDrawn.rowID }) {
            return Array(rows[index...])
        }
        return Array(rows.suffix(Self.firstRows))
    }

    /// The rows opening a chat draws: more than fill a tall window, as replies run.
    fileprivate static let firstRows = 12
    /// The rows each step up draws above the first drawn.
    private static let rowsPerStep = 12

    /// Draws more of the held rows above the first drawn; false when all are drawn.
    private func drawRowsAbove() -> Bool {
        guard let chatID = conversation?.id else { return false }
        let held = heldRows
        let drawn = drawnRows(of: held)
        guard drawn.count < held.count, let first = drawn.first,
              let index = held.firstIndex(where: { $0.id == first.id }) else { return false }
        firstDrawn = (chatID, held[max(0, index - Self.rowsPerStep)].id)
        return true
    }

    /// Draws the held rows from the one showing `messageID` on, if it is above the first drawn.
    private func drawRows(from messageID: String) {
        guard let chatID = conversation?.id else { return }
        let held = heldRows
        guard let target = held.firstIndex(where: { $0.message.id == messageID }),
              let first = drawnRows(of: held).first, let index = held.firstIndex(where: { $0.id == first.id }),
              target < index else { return }
        firstDrawn = (chatID, held[target].id)
    }

    nonisolated static let contentSpace = "conversation-content"

    /// A harness chat with no messages: its logo, and whom a message goes to.
    private func newChatEmptyState(runtimeKind: AgentRuntimeKind) -> some View {
        newChatEmptyState(runtimeKind: runtimeKind, name: agent.map(agentDisplayName) ?? runtimeKind.displayName)
    }

    private func newChatEmptyState(runtimeKind: AgentRuntimeKind?, name: String) -> some View {
        ConversationEmptyState(
            icon: .terminal,
            harnessLogo: runtimeKind.map(HarnessLogo.init(runtimeKind:)),
            title: conversation?.title ?? "New Chat",
            detail: "Send a message to \(name) to start this chat."
        )
    }

    private func conversationChanged(to conversationID: String?) {
        // Made ready hidden, it leaves the chat's tasks as another panel showing it has them.
        if panelPresence?.isShown != false { session?.transcriptState.tasksExpanded = false }
        isUserScrolling = false
        let targetsLibraryMessage = conversationID != nil
            && model.navigation.libraryMessageTarget?.conversationID == conversationID
        transcriptOwnsScroll = targetsLibraryMessage
        scrollState.conversationChanged(to: conversationID)
        if transcriptOwnsScroll { scrollState.setNearBottom(false) }
        scrollPosition = ScrollPosition(idType: String.self)
        measured.refused = nil
        measured.scrollGeneration += 1
        // A page-in begun in the last chat ends there.
        historyGeneration += 1
        isPrependingHistory = false
        visibleLoaderID = nil
        releaseHeldRow()
        rowBand.reset(for: conversationID)
        // What the last chat's choices came to belongs to it, not to this one.
        if attachmentOpenError != nil { attachmentOpenError = nil }
        if projectSelectionError != nil { projectSelectionError = nil }
    }

    /// The folder the session works in, when it has one.
    private var sessionFolder: String? {
        model.workspace.folder(id: conversation?.folderID)?.rootPath
    }

    private static let liveEdgeTolerance = ConversationEnd.liveEdge
    /// How long after a viewport change the scroll view's own moves belong to
    /// it (its follow-up pass came about 8 to 13 ms after).
    private static let viewportSettle: CFTimeInterval = 0.1

    /// Geometry is only measured here. Whether the transcript follows the end
    /// is the reader's: their own scroll, Latest reply, or opening or
    /// selecting something decide it, never a layout pass. Growth and
    /// shrinking at the live edge keep the bottom through the size-change
    /// anchor in the same pass; when a resize leaves the end out of view
    /// anyway, it is put back. Keyboard, wheel and accessibility
    /// scrolls report no scroll phase, so the view moving right after the
    /// reader's own input is the reader too when it leaves the end or arrives
    /// at it; with no such input it is the layout (a resize can move the view
    /// again a pass later), and only puts the end back.
    private func endChanged(from before: TranscriptEnd, to after: TranscriptEnd) {
        // Only what changes something visible is published.
        let obscured = ConversationEnd.isObscured(distance: after.distance)
        if obscured != hasContentBelow { hasContentBelow = obscured }
        measured.endDistance = after.distance
        let resized = after.contentHeight != before.contentHeight || after.viewportHeight != before.viewportHeight
        if resized { measured.resizes += 1 }
        // The view moving with no scroll phase is the reader only when the
        // reader just used a wheel, a navigation key or the pointer on this
        // transcript, or VoiceOver is on: the scroll view also moves on its
        // own (after a window resize it can put back an offset it had before,
        // in a pass with no size change), and a layout never changes
        // following. With that input: when nothing resized, any move away
        // from the end or onto it; when something resized in the same
        // update, one that left the end further away (keeping the bottom
        // never does), or one that reached the end.
        // The scroll view's own move in the passes right after a viewport
        // change is the layout's, even with VoiceOver on.
        let now = CACurrentMediaTime()
        if after.viewportHeight != before.viewportHeight { measured.viewportChangedAt = now }
        let readerInput = ConversationReaderInput.isRecent(for: measured.scrollView, isActivePanel: isActivePanel,
            countsVoiceOver: now - measured.viewportChangedAt > Self.viewportSettle)
        let movedAway = after.distance > max(before.distance, Self.liveEdgeTolerance)
        let arrived = after.distance <= Self.liveEdgeTolerance && before.distance > Self.liveEdgeTolerance
        let moved = after.offset != before.offset
        if !isUserScrolling, !isPrependingHistory, moved, readerInput,
           resized ? movedAway || arrived : after.distance > before.distance || after.distance <= Self.liveEdgeTolerance {
            readerMoved(to: after)
        }
        // The scroll view moved on its own and left the end out of view while following: put it back.
        if !resized, moved, !readerInput, followsBottom, after.distance > 0 {
            measured.restoredResize = nil
            restoreEndAfterLayout()
        }
        // Back at the live edge, the bottom holds instead.
        if after.distance <= Self.liveEdgeTolerance, !isPrependingHistory, heldRowID != nil { releaseHeldRow() }
        if followsBottom, resized, after.distance > 0 { restoreEndAfterLayout() }
    }

    /// Puts the end back after this layout, not inside it. The request only
    /// waits for the layout to end; what it does is decided then, from the
    /// transcript as it is (see `repairEnd`), never from the one that asked.
    private func restoreEndAfterLayout() {
        guard !measured.restoreQueued else { return }
        measured.restoreQueued = true
        Task { @MainActor in
            measured.restoreQueued = false
            endRepairs &+= 1
        }
    }

    /// Puts the end back if the transcript showing now follows it, has it out
    /// of view and is not being scrolled by the reader: at most once for each
    /// change of content or viewport size, so it cannot repeat itself. A
    /// request that finds the reader scrolling does nothing; their scroll
    /// ending asks again.
    private func repairEnd() {
        guard followsBottom, measured.endDistance > 0, measured.restoredResize != measured.resizes else { return }
        measured.restoredResize = measured.resizes
        scrollToEnd()
    }

    /// The reader moved the view: at the live edge it follows again, away from it it stays where they put it.
    private func readerMoved(to end: TranscriptEnd) {
        // Only what changes is set: a scroll ending where it changes nothing draws nothing again.
        if transcriptOwnsScroll { transcriptOwnsScroll = false }
        let atLiveEdge = end.distance <= Self.liveEdgeTolerance
        // A move with no scroll phase leaves the last position the app set (the
        // end, while following) in place, and that would keep pulling the view
        // down: hold it where the reader put it instead.
        if !atLiveEdge, scrollState.isNearBottom { scroll { $0.scrollTo(y: end.offset) } }
        if scrollState.isNearBottom != atLiveEdge { scrollState.setNearBottom(atLiveEdge) }
    }

    private func scrolled(to offset: CGFloat) {
        hold.offset = offset
        measured.offset = offset
        // The reader moved the held row; it holds where they put it.
        if isUserScrolling, heldRowID != nil, let top = hold.top { hold.screenTop = top - offset }
    }

    /// Rows above the held one were laid out or measured again: scroll by
    /// what they moved it, so it stays where it was on screen, whatever
    /// else grows below.
    private func heldRowMoved(to top: CGFloat) {
        hold.top = top
        guard let screenTop = hold.screenTop, !followsBottom else {
            hold.screenTop = top - hold.offset
            return
        }
        let offset = top - screenTop
        guard abs(offset - hold.offset) >= 0.5 else { return }
        hold.offset = offset
        scroll { $0.scrollTo(y: offset) }
    }

    /// Holds the topmost row whose identity survives older rows arriving: a
    /// reply's first part can join a turn that starts above it.
    private func holdTopRow() {
        let drawn = drawnRows(of: heldRows)
        let row = drawn.first { $0.message.role != .assistant } ?? drawn.first
        hold.top = nil
        hold.screenTop = nil
        heldRowID = row?.id
    }

    private func releaseHeldRow() {
        heldRowID = nil
        hold.top = nil
        hold.screenTop = nil
    }

    @MainActor
    private func scrollToLibraryMessage(using proxy: ScrollViewProxy) async {
        guard let item = model.navigation.libraryMessageTarget, item.conversationID == conversation?.id,
              let session else { return }
        let generation = measured.scrollGeneration
        transcriptOwnsScroll = true
        scrollState.setNearBottom(false)
        await session.refresh()
        while !Task.isCancelled, !session.messages.contains(where: { $0.shows(item.messageID) }) {
            if session.isLoadingOlderMessages {
                try? await Task.sleep(for: .milliseconds(25))
                continue
            }
            guard await session.loadOlderMessages() else { break }
        }
        guard !Task.isCancelled, conversation?.id == item.conversationID else { return }
        // Its row is drawn, with those below it, before it is scrolled to,
        // wherever the reader is now.
        if let shown = session.messages.first(where: { $0.shows(item.messageID) }) {
            drawRows(from: shown.id)
            rowBand.keep(shown.id)
        }
        await Task.yield()
        try? await Task.sleep(for: .milliseconds(100))
        // Anything the reader or the app did meanwhile wins over this jump.
        guard !Task.isCancelled, model.navigation.libraryMessageTarget?.id == item.id,
              conversation?.id == item.conversationID, generation == measured.scrollGeneration else { return }
        // A run's reply shows several of its items.
        guard let shownID = session.messages.first(where: { $0.shows(item.messageID) })?.id else {
            session.setError("This source message is no longer available.")
            model.navigation.libraryMessageTarget = nil
            return
        }
        libraryHighlightID = shownID
        scrollState.sourceMessagePositioned(in: item.conversationID)
        scrollPosition = ScrollPosition(idType: String.self)
        measured.refused = nil
        scrollWithoutAnimation(proxy, to: shownID, anchor: .top)
        // Clear of the floating buttons over the top edge, where it can be
        // seen; in a later update, so it is never a second target beside the first.
        try? await Task.sleep(for: .milliseconds(50))
        guard !Task.isCancelled, generation == measured.scrollGeneration else { return }
        scroll { $0.scrollTo(y: max(0, measured.offset - ConversationMetrics.topInset)) }
        try? await Task.sleep(for: .seconds(2))
        if libraryHighlightID == shownID { libraryHighlightID = nil }
        if !Task.isCancelled, model.navigation.libraryMessageTarget?.id == item.id {
            model.navigation.libraryMessageTarget = nil
        }
    }

    /// Pages in older rows above the reader. The row at the top keeps its
    /// place on screen as they are laid out and measured, and the next page
    /// loads only if the loader is still on screen once they have settled.
    @MainActor
    private func prependOlderMessages() async {
        guard let session, !isPrependingHistory else { return }
        let generation = historyGeneration
        isPrependingHistory = true
        repeat {
            holdTopRow()
            // Where the held row is before anything arrives above it.
            var waited = 0
            while hold.screenTop == nil, heldRowID != nil, waited < 50, generation == historyGeneration {
                try? await Task.sleep(for: .milliseconds(10))
                waited += 1
            }
            guard generation == historyGeneration else { return }
            // Rows already held are drawn first; only once all are does a page come.
            if drawRowsAbove() {
                try? await Task.sleep(for: .milliseconds(50))
            } else {
                guard await session.loadOlderMessages() else { break }
                try? await Task.sleep(for: .milliseconds(300))
            }
            guard generation == historyGeneration else { return }
        } while visibleLoaderID != nil && visibleLoaderID == currentLoaderID
        if generation == historyGeneration { isPrependingHistory = false }
    }

    private func scrollWithoutAnimation(_ proxy: ScrollViewProxy, to id: some Hashable, anchor: UnitPoint) {
        var transaction = Transaction(animation: nil)
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            proxy.scrollTo(id, anchor: anchor)
        }
    }

}

func nonemptyString(_ value: String?) -> String? {
    guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines),
          !trimmed.isEmpty else { return nil }
    return trimmed
}

/// What a transcript's rows and views ask its chat to do. One object for the
/// chat view's life, so rows compare equal from pass to pass; the chat sets
/// its actions again on every pass, so each acts for the chat as it is then.
/// Rows pass what is theirs (the item a file belongs to) as arguments.
/// The actions hold the chat view, whose state holds this object, so they
/// are let go while the view is not shown (`retire`).
@MainActor
final class ConversationRowActions {
    var openAttachment: (SessionMessageAttachment) -> Void = { _ in }
    /// The URL of a file a reply refers to: the item whose library entries carry it, and its source.
    var resolveFile: (_ libraryItemID: String, _ source: String) async throws -> URL = { _, _ in throw CancellationError() }
    var continueSession: () -> Void = {}
    /// The row held in place while older rows are laid out above it moved to this top.
    var heldRowMoved: (CGFloat) -> Void = { _ in }
    var transcriptInteraction: @MainActor () -> Void = {}
    var cite: @MainActor (ConversationCitation) -> Void = { _ in }
    var activityDetails: @MainActor (_ runID: String, _ activityID: String) async throws -> AgentRunActivity? = { _, _ in nil }
    /// The view is not shown: its actions are let go, and none are set until it shows again.
    private(set) var isRetired = false

    func retire() {
        isRetired = true
        openAttachment = { _ in }
        continueSession = {}
        heldRowMoved = { _ in }
        transcriptInteraction = {}
        cite = { _ in }
        activityDetails = { _, _ in nil }
    }

    func reinstate() { isRetired = false }

    /// The two the transcript's environment carries, each made once, so the
    /// views reading them see the same closure on every pass.
    private(set) lazy var forwardedInteraction: @MainActor () -> Void = { [weak self] in
        self?.transcriptInteraction()
    }
    private(set) lazy var forwardedCite: @MainActor (ConversationCitation) -> Void = { [weak self] citation in
        self?.cite(citation)
    }
    private(set) lazy var forwardedActivityDetails: @MainActor (_ runID: String, _ activityID: String) async throws
        -> AgentRunActivity? = { [weak self] runID, activityID in
            try await self?.activityDetails(runID, activityID)
        }
}

/// A chat's rows from the first drawn on, laid out eagerly; those far from
/// what shows stand in at their height (`ConversationRowBand`). Its own view,
/// equal while the chat, the first drawn, held and highlighted rows and the
/// row actions are the same, so a pass of the chat for anything else (a
/// keystroke in the composer, another panel becoming active) does not
/// compare the rows again. What the rows show it reads from the session
/// itself, so a change to the chat draws them again.
private struct ConversationTranscriptRows: View, Equatable {
    let session: SessionStore
    let firstRowID: String
    /// The notice that the chat's native session is gone may offer to continue it.
    let offersContinue: Bool
    let heldRowID: String?
    let highlightedRowID: String?
    let highlight: Color
    let actions: ConversationRowActions
    /// Which rows are drawn and which stand in; what it reads it observes.
    let band: ConversationRowBand
    @Environment(\.conversationTranscriptInteraction) private var chatInteraction

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.session === rhs.session && lhs.firstRowID == rhs.firstRowID && lhs.offersContinue == rhs.offersContinue
            && lhs.heldRowID == rhs.heldRowID && lhs.highlightedRowID == rhs.highlightedRowID
            && lhs.highlight == rhs.highlight && lhs.actions === rhs.actions && lhs.band === rhs.band
    }

    /// A row drawn wherever it is: its height can change by itself, or it
    /// holds what the reader opened or is shown there.
    private func drawsAnyway(_ row: ConversationMessageRow, run: WorkspaceRunRecord?,
                             activities: [String: [WorkspaceRunActivityRecord]], expandedRuns: Set<String>) -> Bool {
        let message = row.message
        if row.id == heldRowID || row.id == highlightedRowID || !message.attachments.isEmpty { return true }
        if AssistantStreamingText.isStreaming(messageStatus: message.status, runStatus: run?.status) { return true }
        guard let run else { return false }
        return run.status == .running || run.status == .queued || expandedRuns.contains(run.id)
            || band.hasVisualReply(run.id, in: activities[run.id] ?? [])
    }

    /// The rows of the messages `session` holds, in order. An empty reply to
    /// a run that has not started yet is not shown.
    static func rows(of session: SessionStore) -> [ConversationMessageRow] {
        let runs = session.runsByAssistantMessageID
        return session.messages.flatMap { message in
            message.role != .assistant || !message.content.isEmpty || runs[message.id]?.status != .queued
                ? ConversationMessageLayout.rows(messageID: message.id, role: message.role)
                    .map { ConversationMessageRow(message: message, layout: $0) }
                : []
        }
    }

    var body: some View {
        let runs = session.runsByAssistantMessageID
        let activities = session.activitiesByRunID
        // Only while the runtime still has no session and its owner can take the request.
        let continueNoticeID = offersContinue && session.isNativeSessionGone && session.isOwnerReachable
            ? session.goneNoticeID : nil
        let held = Self.rows(of: session)
        let rows = held.firstIndex { $0.id == firstRowID }.map { Array(held[$0...]) }
            ?? Array(held.suffix(CloudConversation.firstRows))
        let _ = band.chatInteraction = chatInteraction
        let _ = band.passes
        let expandedRuns = session.transcriptState.expandedRunIDs
        let pieces = band.pieces(rows, of: session.sessionID, gap: \.layout.spacingBefore) { row in
            drawsAnyway(row, run: runs[row.message.id], activities: activities, expandedRuns: expandedRuns)
        }
        let firstID = rows.first?.id
        // Drawn as an equatable view, the rows are one view in the transcript's
        // stack, so they have a stack of their own: without one SwiftUI stacks
        // them with its default spacing, on top of each row's own gap.
        VStack(spacing: 0) {
            ForEach(pieces) { piece in
                switch piece {
                case .row(let row):
                    let run = runs[row.message.id]
                    ConversationTranscriptRow(
                        message: row.message,
                        layout: row.layout,
                        gap: row.id == firstID ? 0 : row.layout.spacingBefore,
                        run: run.flatMap { $0.status == .queued ? nil : $0 },
                        activities: run.map { activities[$0.id] ?? [] } ?? [],
                        offersContinue: continueNoticeID != nil && row.message.id == continueNoticeID,
                        isHeld: row.id == heldRowID,
                        highlight: row.id == highlightedRowID ? highlight : nil,
                        actions: actions,
                        band: band
                    )
                    .equatable()
                    .id(row.id)
                case .standIn(_, let height):
                    Color.clear.frame(height: height)
                }
            }
        }
    }
}

/// One drawn row of a chat. Its own view, equal while what it shows is the
/// same, so a pass of the rows for one row draws only that one again.
private struct ConversationTranscriptRow: View, Equatable {
    let message: WorkspaceMessageRecord
    let layout: ConversationMessageLayout.Row
    /// The gap above it.
    let gap: CGFloat
    let run: WorkspaceRunRecord?
    let activities: [WorkspaceRunActivityRecord]
    let offersContinue: Bool
    /// The row keeps its place on screen while older rows are laid out above it.
    let isHeld: Bool
    let highlight: Color?
    let actions: ConversationRowActions
    let band: ConversationRowBand

    private var rowID: String { layout.id }

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.layout == rhs.layout && lhs.gap == rhs.gap && lhs.isHeld == rhs.isHeld && lhs.highlight == rhs.highlight
            && lhs.actions === rhs.actions && lhs.band === rhs.band && lhs.message == rhs.message && lhs.run == rhs.run
            && lhs.activities == rhs.activities && lhs.offersContinue == rhs.offersContinue
    }

    var body: some View {
        MessageRow(
            message: message,
            run: run,
            activities: activities,
            layout: layout,
            offersContinue: offersContinue,
            actions: actions
        )
        .equatable()
        .environment(\.conversationTranscriptInteraction, band.interaction(in: rowID))
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { [band, rowID] height in
            band.measured(rowID, height: height)
        }
        .background {
            if isHeld {
                Color.clear.onGeometryChange(for: CGFloat.self) { geometry in
                    geometry.frame(in: .named(CloudConversation.contentSpace)).minY
                } action: { [actions] top in
                    actions.heldRowMoved(top)
                }
            }
        }
        .background(highlight ?? Color.clear)
        .padding(.top, gap)
    }
}

struct MessageRow: View, Equatable {
    /// What Copy puts before a reply's text: its visual replies' text, if any.
    static func copyLead(_ keys: [String]) -> (@MainActor @Sendable () async -> String?)? {
        guard !keys.isEmpty else { return nil }
        return { @MainActor @Sendable in await ConversationVisualReplyText.text(of: keys) }
    }

    let message: WorkspaceMessageRecord
    let run: WorkspaceRunRecord?
    let activities: [WorkspaceRunActivityRecord]
    let layout: ConversationMessageLayout.Row
    /// The notice that the chat's native session is gone offers to continue it.
    let offersContinue: Bool
    let actions: ConversationRowActions
    @Environment(\.conversationCopyScope) private var copyScope
    @Environment(\.conversationTranscriptState) private var transcriptState

    /// The same data draws the same row: a pass of the transcript for its
    /// scroll or layout leaves the row as it is.
    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.message == rhs.message && lhs.run == rhs.run && lhs.activities == rhs.activities && lhs.layout == rhs.layout
            && lhs.offersContinue == rhs.offersContinue && lhs.actions === rhs.actions
    }

    private var isStreaming: Bool {
        AssistantStreamingText.isStreaming(messageStatus: message.status, runStatus: run?.status)
    }

    /// While its turn runs with its work folded, the agent's newest note stays
    /// where the reply goes until the next one takes its place. With the work
    /// open, the note shows in its place in the work instead.
    private var keepsLatestNote: Bool {
        guard let run, run.status == .running else { return false }
        let key = ConversationTranscriptState.disclosureKey(runID: run.id, itemID: "turn:running")
        return transcriptState?.isExpanded(key) != true
    }

    var body: some View {
        if message.notice?.subagents?.isEmpty == false {
            ConversationSubagentNotice(message: message)
        } else if message.role == .system, message.notice?.kind == .harnessSwitched, let notice = message.notice {
            HarnessHandoffDivider(notice: notice)
        } else if message.role == .system, message.notice?.kind == .modelChanged, let notice = message.notice {
            ModelChangeDivider(notice: notice)
        } else if message.role == .system, let notice = message.notice,
                  notice.kind == .pullRequestUpdate || notice.kind == .pullRequestEnded {
            ConversationPullRequestNotice(notice: notice)
        } else if message.role == .system {
            HStack(spacing: ConversationMetrics.labelGap) {
                Image(systemName: "info.circle")
                Text(message.content)
                    .lineLimit(1)
                if offersContinue {
                    ConversationTextButton("Continue") { actions.continueSession() }
                }
            }
            .font(.system(size: 12))
            .foregroundStyle(WovenPalette.mutedForeground)
        } else if layout.content == .fileChanges {
            HStack {
                ConversationChangedFilesCard(records: activities)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Spacer(minLength: 0)
            }
            .fixedSize(horizontal: false, vertical: true)
        } else if message.role == .user {
            let text = message.senderKind == .goal ? "Continuing toward the goal." : message.content
            ConversationMessageRowLayout {
                VStack(alignment: .trailing, spacing: ConversationMetrics.labelGap) {
                    WorkspaceIncomingAgentHeader(message: message)
                    ConversationUserMessage(
                        content: text,
                        attachments: message.attachments,
                        references: message.references,
                        onOpenAttachment: { actions.openAttachment($0) }
                    )
                    ConversationMessageActions(text: text, createdAt: message.createdAt)
                }
            }
            .fixedSize(horizontal: false, vertical: true)
            .conversationMessageHover()
        } else {
            assistantTurn(AssistantTurnDisplays.display(
                sessionID: message.conversationID, messageID: message.id, content: message.content,
                isStreaming: isStreaming, keepsLatestNote: keepsLatestNote, records: activities))
        }
    }

    /// The display is worked out once for each change of the reply or its
    /// run's records, and shared by every part.
    @ViewBuilder
    private func assistantTurn(_ display: AssistantTurnDisplay) -> some View {
        let reply = display.reply
        // Text the work transcript leaves to the response below it.
        let hasResponseText = display.hasResponseText
        // The files the agent handed back show with the reply, even one with no words.
        let handedFiles = message.attachments.compactMap(\.attachment)
        let showsReply = ConversationMessageLayout.showsAssistantBody(
            content: message.content,
            displayedBody: reply,
            failedRunError: run?.status == .failed ? run?.error : nil
        ) || !handedFiles.isEmpty
        // This answer's visual replies, in the order they show, as Copy reads them.
        let visualKeys: [String] = activities.compactMap(\.activity.htmlRender)
            .map { ConversationVisualReplyText.key(scope: copyScope, item: $0.id) }
        HStack {
            // Each part owns the gap above it: the work log ends with the
            // gap to the reply, and the previews and card start with theirs.
            VStack(alignment: .leading, spacing: 0) {
                // The harness and model the turn ran with, or runs with.
                if let ran = run?.ran {
                    HarnessModelLabel(stamp: ran, size: 11)
                        .font(.system(size: 11.5))
                        .foregroundStyle(WovenPalette.mutedForeground)
                        .padding(.bottom, ConversationMetrics.labelGap)
                }
                if let run {
                    ConversationWorkTranscript(
                        run: run,
                        records: activities,
                        commentaryIDs: display.commentaryIDs,
                        hasFollowingResponse: hasResponseText && showsReply,
                        replyStartsWithBox: display.replyStartsWithBox,
                        timeline: display.timeline,
                        orderedActivities: display.orderedActivities
                    )
                }
                if showsReply {
                    ConversationResponse(
                        content: reply,
                        isStreaming: isStreaming,
                        isCut: !isStreaming && (run?.status == .cancelled || run?.status == .failed),
                        // The running turn's dots, under the text it is writing.
                        showsRunningDots: run?.status == .running && hasResponseText,
                        fileRow: ConversationFileRow(messageID: message.libraryItemID) { [actions, libraryItemID = message.libraryItemID] source in
                            try await actions.resolveFile(libraryItemID, source)
                        },
                        handedFiles: handedFiles,
                        createdAt: message.createdAt
                    )
                    // Copy takes the whole answer: the visual replies' text above the reply's.
                    .environment(\.conversationCopyLead, Self.copyLead(visualKeys))
                } else if !hasResponseText, let run, run.status != .running, !visualKeys.isEmpty {
                    // An answer that is only a visual reply can be copied too:
                    // the page's readable text, from the same action row.
                    ConversationMessageActions(text: nil, createdAt: message.createdAt)
                        .environment(\.conversationCopyLead, Self.copyLead(visualKeys))
                        .padding(.top, ConversationMetrics.entryGap)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            Spacer(minLength: 0)
        }
        .fixedSize(horizontal: false, vertical: true)
        .conversationMessageHover()
    }
}

private struct PendingTurn: View {
    let pending: PendingSend

    var body: some View {
        VStack(alignment: .leading, spacing: ConversationMetrics.turnGap) {
            ConversationMessageRowLayout {
                VStack(alignment: .trailing, spacing: ConversationMetrics.labelGap) {
                    ConversationUserMessage(content: pending.message, attachments: pending.attachments.compactMap {
                        guard case .file(let file) = $0 else { return nil }
                        return SessionMessageAttachment(id: file.id, kind: file.kind, fileName: file.fileName,
                            mimeType: file.mimeType, sizeBytes: file.sizeBytes, contentHash: file.contentHash)
                    }, references: pending.attachments.compactMap {
                        guard case .reference(let ref) = $0 else { return nil }
                        return SessionMessageReference(id: ref.id, kind: ref.kind, title: ref.titleSnapshot)
                    })
                    ConversationMessageActions(text: pending.message, createdAt: pending.started)
                }
            }
            .fixedSize(horizontal: false, vertical: true)
            .conversationMessageHover()
            VStack(alignment: .leading, spacing: 0) {
                ConversationWorkTranscript.workingLabel(startedAt: nil)
                    .font(.system(size: NSFont.systemFontSize).monospacedDigit())
                    .foregroundStyle(WovenPalette.mutedForeground)
                if pending.worktree {
                    ConversationThinkingLabel(text: "Creating worktree and starting chat",
                                              systemImage: "arrow.triangle.branch", isActive: true)
                        .padding(.top, ConversationMetrics.sectionGap)
                }
                ConversationRunningDots()
                    .padding(.top, pending.worktree ? ConversationMetrics.labelGap : ConversationMetrics.entryGap)
                    .padding(.leading, pending.worktree ? ConversationMetrics.textInset : 0)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct ConversationUserMessage: View {
    let content: String
    let attachments: [SessionMessageAttachment]
    let references: [SessionMessageReference]
    var onOpenAttachment: ((SessionMessageAttachment) -> Void)? = nil
    /// Images show as pictures; other files, and images this Mac cannot fetch, as chips.
    private var images: [Attachment] {
        attachments.compactMap { attachment in
            guard attachment.kind == .image, let digest = attachment.contentHash else { return nil }
            return Attachment(name: attachment.fileName, mimeType: attachment.mimeType, digest: digest, size: attachment.sizeBytes)
        }
    }

    private var files: [SessionMessageAttachment] {
        attachments.filter { $0.kind != .image || $0.contentHash == nil }
    }

    var body: some View {
        ConversationUserBubble(content: content, hasAttachments: !attachments.isEmpty || !references.isEmpty) {
            if !images.isEmpty { ConversationAttachmentImages(images: images) }
            if !files.isEmpty || !references.isEmpty {
                LazyVGrid(
                    columns: [GridItem(.adaptive(minimum: 150), spacing: ConversationMetrics.labelGap)],
                    spacing: ConversationMetrics.labelGap
                ) {
                    ForEach(files) { attachment in
                        Button { onOpenAttachment?(attachment) } label: {
                            PersistedAttachmentChip(
                                icon: attachment.kind == .image ? "photo" : "doc",
                                title: attachment.fileName,
                                detail: ByteCountFormatter.string(
                                    fromByteCount: attachment.sizeBytes,
                                    countStyle: .file
                                )
                            )
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .disabled(onOpenAttachment == nil)
                        .accessibilityLabel("Open \(attachment.fileName)")
                        .help("Open \(attachment.fileName)")
                    }
                    ForEach(references) { reference in
                        PersistedAttachmentChip(
                            icon: reference.kind == .note ? "note.text" : "bubble.left.and.bubble.right",
                            title: reference.title,
                            detail: reference.kind == .note ? "Note" : "Conversation"
                        )
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }
}

struct PersistedAttachmentChip: View {
    @Environment(\.wovenTheme) private var theme
    let icon: String
    let title: String
    let detail: String

    var body: some View {
        HStack(spacing: 7) {
            Image(systemName: icon)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(WovenPalette.primary)
            VStack(alignment: .leading, spacing: 1) {
                Text(title).lineLimit(1)
                Text(detail)
                    .font(.system(size: 10.5))
                    .foregroundStyle(WovenPalette.mutedForeground)
            }
        }
        .font(.system(size: 11.5, weight: .medium))
        .padding(.horizontal, 9)
        .padding(.vertical, 7)
        .background(theme.palette.surface.opacity(0.75))
        .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
    }
}

/// A session on a Mac that is missing a permission it needs. Full-width quiet
/// notice above the composer, matching the composer setup notices.
/// Notices above the composer sit on the window's colour under their tint:
/// the chat scrolls beneath them and must not show through.
private struct MacAccessNotice: View {
    @Environment(\.wovenTheme) private var theme
    let message: String
    let openSettings: (() -> Void)?

    var body: some View {
        // Opaque over the chat, so a debug still draws it over web pictures too.
        Group {
            if let openSettings {
                Button(action: openSettings) { label(showsArrow: true) }
                    .buttonStyle(SettingsQuietButtonStyle(horizontalPadding: 12, minimumHeight: 32))
                    .background(theme.palette.themeWhisper,
                        in: RoundedRectangle(cornerRadius: WovenMetrics.controlRadius, style: .continuous))
                    .background(theme.palette.surface,
                        in: RoundedRectangle(cornerRadius: WovenMetrics.controlRadius, style: .continuous))
                    .help("Open Settings → Permissions & Access")
            } else {
                label(showsArrow: false)
                    .padding(.horizontal, 12)
                    .frame(minHeight: 32)
                    .background(theme.palette.themeWhisper,
                        in: RoundedRectangle(cornerRadius: WovenMetrics.controlRadius, style: .continuous))
                    .background(theme.palette.surface,
                        in: RoundedRectangle(cornerRadius: WovenMetrics.controlRadius, style: .continuous))
            }
        }
        .conversationCoverSnapshot(radius: WovenMetrics.controlRadius)
    }

    private func label(showsArrow: Bool) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(message)
                .font(.system(size: 12.5, weight: .regular))
                .foregroundStyle(WovenPalette.mutedForeground)
                .multilineTextAlignment(.leading)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            if showsArrow {
                Image(systemName: "arrow.right")
                    .font(.system(size: 11, weight: .regular))
                    .foregroundStyle(WovenPalette.mutedForeground)
                    .accessibilityHidden(true)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, 6)
    }
}

/// Whether the reader is scrolling a transcript, observed only where it is read.
@MainActor
@Observable
private final class TranscriptScrollActivity {
    var isUserScrolling = false
}

/// While the reader scrolls, the rows take no pointer. Its own view, so a
/// scroll starting or ending updates only this.
private struct TranscriptScrollHitTesting: ViewModifier {
    let activity: TranscriptScrollActivity

    func body(content: Content) -> some View {
        content.allowsHitTesting(!activity.isUserScrolling)
    }
}

/// Scroll measurements read in callbacks, and so not observed.
private final class TranscriptMeasurements {
    /// How far the end is below what shows.
    var endDistance: CGFloat = 0
    /// The offset, as `scrollTo(y:)` takes it.
    var offset: CGFloat = 0
    /// Where the reader's own scroll began.
    var readerScrollStart: CGFloat = 0
    /// Counts the reader's and the app's explicit scroll actions (Latest
    /// reply, send, opening a chat, the reader's own scroll): positioning
    /// begun before the latest one (a Library source, a page-in's held row)
    /// gives way to it.
    var scrollGeneration = 0
    /// How many times the content or viewport has changed size, the change
    /// the end was last put back for, and whether a put-back is queued.
    var resizes = 0
    /// When the viewport last changed size.
    var viewportChangedAt: CFTimeInterval = 0
    var restoredResize: Int?
    var restoreQueued = false
    /// The transcript the scroll view on screen shows; a position written
    /// back for any other is ignored.
    var shown: TranscriptIdentity?
    /// The scroll view that shows this transcript.
    weak var scrollView: NSScrollView?
    /// The scroll view's write-backs that changed the position in this turn
    /// of the main run loop, and the last one refused since, which the next
    /// target the app sets starts from.
    private var writeBacks = 0
    var refused: (identity: TranscriptIdentity, position: ScrollPosition)?

    /// Whether to take one more write-back in this turn. The scroll view
    /// writes back once or twice for each target or scroll it applies; past
    /// `writeBackLimit` in one turn it is applying targets over and over.
    /// What starts that is not known, so the first refusal of a turn is
    /// logged, in every build.
    @MainActor func admitsWriteBack(for chatID: String?) -> Bool {
        if writeBacks == 0 { DispatchQueue.main.async { [self] in writeBacks = 0 } }
        writeBacks += 1
        #if DEBUG
        DebugBenchmark.shared.scrollWritesInTurn(writeBacks)
        #endif
        if writeBacks == Self.writeBackLimit + 1 {
            Self.log.fault("""
                A transcript's scroll view wrote back more than \(Self.writeBackLimit) positions \
                in one turn; the rest are refused (chat \(chatID ?? "none", privacy: .private))
                """)
        }
        return writeBacks <= Self.writeBackLimit
    }

    private static let writeBackLimit = 16
    private static let log = Logger(subsystem: Bundle.main.bundleIdentifier ?? "wovenmatter.desktop", category: "transcript")
}

/// The first row a transcript draws (`CloudConversation.firstDrawn`).
private final class FirstDrawnRow {
    var value: (chatID: String, rowID: String)?
}

/// Where the held row is, read in layout callbacks and so not observed.
private final class HeldRowPosition {
    /// The scroll offset, as `scrollTo(y:)` takes it.
    var offset: CGFloat = 0
    /// The held row's top in the content.
    var top: CGFloat?
    /// The held row's top from the top of the visible area.
    var screenTop: CGFloat?
}

/// A transcript's scroll view: one per chat, made again when its first view
/// arrives, so each opens at the bottom in its first layout.
/// The end of a transcript as its scroll view measures it: how far the end
/// is below what shows, where the view is, and the sizes that move them.
private struct TranscriptEnd: Equatable {
    let distance: CGFloat
    let offset: CGFloat
    let contentHeight: CGFloat
    let viewportHeight: CGFloat

    init(_ geometry: ScrollGeometry) {
        distance = max(0, geometry.contentSize.height - geometry.visibleRect.maxY).rounded()
        // As `scrollTo(y:)` takes it.
        offset = (geometry.contentOffset.y + geometry.contentInsets.top).rounded()
        contentHeight = geometry.contentSize.height.rounded()
        viewportHeight = geometry.containerSize.height.rounded()
    }
}

private struct TranscriptIdentity: Hashable {
    let conversationID: String?
    let hasLoaded: Bool
}

/// When the reader last scrolled by wheel or key, and where: a transcript move
/// in the same moment is theirs, even when the content resized in the same
/// update. A wheel counts for the transcript under the pointer, a navigation
/// key for the active panel of the key window.
///
/// The transcript under the pointer is found from the few transcripts on
/// screen and what lies over them (see `ConversationReaderCover`), never by
/// hit-testing the window: that costs as much as everything the window
/// shows, on every event of a scroll.
@MainActor enum ConversationReaderInput {
    private static var lastWheel = Date.distantPast
    private static var wheelScrollViews: [ObjectIdentifier] = []
    /// The transcripts' scroll views, as their content reports them.
    private static let transcripts = NSHashTable<NSScrollView>.weakObjects()
    /// Views laid over transcripts, such as a composer: input there is not the reader's.
    fileprivate static let covers = NSHashTable<NSView>.weakObjects()
    private static var lastKey = Date.distantPast
    private static weak var keyWindow: NSWindow?
    private static var monitor: Any?
    private static var users = 0

    /// A wheel or the pointer over this transcript, or a navigation key in its
    /// window while it is the active panel, within the last half second; or
    /// VoiceOver, whose scrolls come with no event the app sees.
    static func isRecent(for scrollView: NSScrollView?, isActivePanel: Bool, countsVoiceOver: Bool = true) -> Bool {
        guard let scrollView else { return false }
        if countsVoiceOver, NSWorkspace.shared.isVoiceOverEnabled { return true }
        let now = Date()
        if now.timeIntervalSince(lastWheel) < 0.5, wheelScrollViews.contains(ObjectIdentifier(scrollView)) { return true }
        return isActivePanel && now.timeIntervalSince(lastKey) < 0.5 && keyWindow != nil && keyWindow === scrollView.window
    }

    /// A transcript's scroll view, each time its content is laid out in one.
    fileprivate static func register(_ scrollView: NSScrollView) {
        transcripts.add(scrollView)
    }

    /// The transcript shown at this point of the window, unless something lies over it there.
    /// Each scroll view is asked afresh: a chat switch can replace one in the middle of a gesture.
    private static func transcript(at location: NSPoint, in window: NSWindow) -> NSScrollView? {
        func shows(_ view: NSView) -> Bool {
            view.window === window && !view.isHiddenOrHasHiddenAncestor
                && view.convert(view.visibleRect, to: nil).contains(location)
        }
        guard let scrollView = transcripts.allObjects.first(where: shows) else { return nil }
        return covers.allObjects.contains(where: shows) ? nil : scrollView
    }

    /// A move of these scroll views (and those around them) as a wheel makes.
    static func noteWheel(over view: NSView?) {
        var scrollViews: [ObjectIdentifier] = []
        var current = view
        while let next = current {
            if let scroll = next as? NSScrollView { scrollViews.append(ObjectIdentifier(scroll)) }
            current = next.superview
        }
        wheelScrollViews = scrollViews
        lastWheel = Date()
    }

    /// Watches the app's own wheel and navigation-key events while any
    /// transcript is shown. A key counts only outside text editing: a space
    /// typed in the composer is not the reader scrolling; one with a reply's
    /// read-only text focused is.
    static func start() {
        users += 1
        guard monitor == nil else { return }
        let keys: Set<UInt16> = [115, 116, 119, 121, 125, 126, 49]   // home, page up, end, page down, down, up, space
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.scrollWheel, .keyDown, .leftMouseDown, .leftMouseDragged]) { event in
            // A drag on the scroller, or one selecting text past the edge, scrolls
            // too; one resizing the window does not.
            if event.type != .keyDown, let window = event.window, !window.inLiveResize {
                noteWheel(over: transcript(at: event.locationInWindow, in: window))
            } else if event.type == .keyDown, keys.contains(event.keyCode), let window = NSApp.keyWindow,
                      (window.firstResponder as? NSText)?.isEditable != true {
                keyWindow = window
                lastKey = Date()
            }
            return event
        }
    }

    static func stop() {
        users = max(0, users - 1)
        guard users == 0, let monitor else { return }
        NSEvent.removeMonitor(monitor)
        self.monitor = nil
    }
}

/// Hands back the scroll view a transcript's content sits in, and registers
/// it as a transcript for the reader's input.
private struct ConversationScrollViewReader: NSViewRepresentable {
    let found: (NSScrollView?) -> Void
    func makeNSView(context: Context) -> NSView { NSView() }
    func makeCoordinator() -> Coordinator { Coordinator() }
    /// Looks once after the updates of a turn, however many there were,
    /// with the latest callback: not a queued look for every update.
    func updateNSView(_ view: NSView, context: Context) {
        let coordinator = context.coordinator
        coordinator.found = found
        guard !coordinator.isQueued else { return }
        coordinator.isQueued = true
        DispatchQueue.main.async { [weak view] in
            coordinator.isQueued = false
            let found = coordinator.found
            // Not kept: it holds the transcript's state until the next update.
            coordinator.found = { _ in }
            let scrollView = view?.enclosingScrollView
            if let scrollView { ConversationReaderInput.register(scrollView) }
            found(scrollView)
        }
    }

    @MainActor
    final class Coordinator {
        var found: (NSScrollView?) -> Void = { _ in }
        var isQueued = false
    }
}

/// Marks what it is the background of as lying over transcripts (a composer,
/// a drawer's dimming): a wheel or click there is not the reader moving the
/// transcript beneath.
struct ConversationReaderCover: NSViewRepresentable {
    func makeNSView(context: Context) -> CoverView { CoverView() }
    func updateNSView(_ view: CoverView, context: Context) {}

    final class CoverView: NSView {
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if window == nil { ConversationReaderInput.covers.remove(self) } else { ConversationReaderInput.covers.add(self) }
        }
        // Only marks a place: input goes to what is drawn there.
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }
}

/// A move from the composer that its server asked about: whether to clone
/// the chat's repository there, or whether its working agent keeps going.
private struct ComposerMoveQuestion {
    let conversation: WorkspaceConversationRecord
    let machineID: String
    let folderID: String?
    let clone: Bool
    let keepGoing: Bool?
    let question: String
    let asksToClone: Bool
}
