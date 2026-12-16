import QuickLook
import SwiftUI

/// One row of the transcript: a message, or one part of it.
private struct TranscriptRow: Identifiable {
    let message: WorkspaceMessageRecord
    let layout: ConversationMessageLayout.Row
    var id: String { layout.id }
}

/// The open chat's transcript, drawn with the Mac's own message, reply and
/// work views. It follows the live edge only while the reader is there; a
/// control returns to the latest reply. Older messages page in on request.
struct ChatTranscript: View {
    let app: ApplicationModel
    let session: SessionStore
    @State private var scrollState = ConversationScrollState()
    @State private var isUserScrolling = false
    @State private var transcriptOwnsScroll = false
    @State private var scrollRevision = 0
    @State private var isLoadingOlder = false
    @State private var preview: URL?
    @State private var previewError: String?
    /// What the rows ask the chat to do, one object for the view's life so
    /// rows compare equal from pass to pass.
    @State private var rowActions = ConversationRowActions()
    /// This transcript's own scope for Copy reading its visual replies.
    @State private var copyScope = UUID()

    var body: some View {
        let actions = refreshedRowActions()
        let runs = session.runsByAssistantMessageID
        let activities = session.activitiesByRunID
        let continueNoticeID = session.isNativeSessionGone && session.isOwnerReachable
            && app.workspace.conversation(id: session.sessionID)?.isArchived == false ? session.goneNoticeID : nil
        let rows = visibleMessages.flatMap { message in
            ConversationMessageLayout.rows(messageID: message.id, role: message.role)
                .map { TranscriptRow(message: message, layout: $0) }
        }
        ScrollViewReader { proxy in
            ScrollView {
                VStack(spacing: 0) {
                    if session.hasOlderMessages {
                        Button(isLoadingOlder ? "Loading…" : "Load older messages", systemImage: "arrow.up") {
                            loadOlder()
                        }
                        .font(.caption)
                        .buttonStyle(WovenQuietButtonStyle())
                        .disabled(isLoadingOlder)
                        .padding(.bottom, 24)
                        .accessibilityIdentifier("chat-load-older")
                    }
                    ForEach(rows) { row in
                        let run = runs[row.message.id]
                        // A row whose data is the same as in the last pass is not drawn again.
                        MessageRow(
                            message: row.message,
                            run: run.flatMap { $0.status == .queued ? nil : $0 },
                            activities: run.map { activities[$0.id] ?? [] } ?? [],
                            layout: row.layout,
                            offersContinue: continueNoticeID != nil && row.message.id == continueNoticeID,
                            actions: actions)
                        .equatable()
                        .id(row.id)
                        .padding(.top, row.id == rows.first?.id ? 0 : row.layout.spacingBefore)
                    }
                    // The room the composer fades over, part of the end so following it shows all of the last line.
                    Color.clear.frame(height: 32).id(Self.end)
                }
                .frame(maxWidth: ConversationMetrics.column)
                .frame(maxWidth: .infinity)
                .padding(.horizontal, 18)
                .padding(.top, 12)
            }
            .scrollDismissesKeyboard(.interactively)
            .defaultScrollAnchor(.bottom, for: .initialOffset)
            .defaultScrollAnchor(.top, for: .sizeChanges)
            // The same two values on every pass, so the views reading
            // them are not drawn again for it; each calls this pass's action.
            .environment(\.conversationTranscriptInteraction,
                         ConversationTranscriptInteraction(owner: actions, perform: actions.forwardedInteraction))
            .environment(\.conversationActivityDetails,
                         ConversationActivityLoader(owner: actions, load: actions.forwardedActivityDetails))
            .onScrollPhaseChange { _, phase in
                isUserScrolling = phase == .interacting || phase == .tracking || phase == .decelerating
                if isUserScrolling {
                    transcriptOwnsScroll = false
                    scrollRevision += 1
                }
            }
            .onScrollGeometryChange(for: ConversationGeometry.self) { ConversationGeometry($0) } action: { old, new in
                if scrollState.geometryChanged(from: old, to: new, isUserScrolling: isUserScrolling,
                                               transcriptOwnsScroll: transcriptOwnsScroll, isPrependingHistory: isLoadingOlder) {
                    followBottom(proxy)
                }
            }
            .onChange(of: session.sessionID, initial: true) { _, id in
                scrollRevision += 1
                isUserScrolling = false
                transcriptOwnsScroll = false
                scrollState.conversationChanged(to: id)
                contentChanged(proxy)
            }
            .onChange(of: session.messages.last?.id) { _, _ in contentChanged(proxy) }
            .onChange(of: session.hasLoaded) { _, _ in contentChanged(proxy) }
            .overlay(alignment: .bottom) {
                if !scrollState.isNearBottom, !rows.isEmpty {
                    LatestReplyButton { showLatest(proxy) }.padding(.bottom, 10)
                }
            }
        }
        // The row actions hold this view, whose state holds them: let them go
        // while it is not shown, and set them again when it shows.
        .onAppear {
            rowActions.reinstate()
            _ = refreshedRowActions()
        }
        .onDisappear { rowActions.retire() }
        .environment(\.conversationCopyScope, copyScope)
        .environment(\.conversationTranscriptState, session.transcriptState)
        .environment(\.conversationFolder, app.workspace.folder(id: app.workspace.conversation(id: session.sessionID)?.folderID)?.rootPath)
        .quickLookPreview($preview)
        .alert("Could not open attachment", isPresented: Binding(
            get: { previewError != nil }, set: { if !$0 { previewError = nil } })) {
            Button("OK", role: .cancel) { previewError = nil }
        } message: { Text(previewError ?? "") }
    }

    private static let end = "chat-end"

    /// `rowActions`, set to act for the chat as it is in this pass, unless
    /// the view is not shown.
    private func refreshedRowActions() -> ConversationRowActions {
        let actions = rowActions
        guard !actions.isRetired else { return actions }
        actions.openAttachment = { attachment in openAttachment(attachment) }
        actions.continueSession = { [session] in Task { await session.continueSession() } }
        actions.transcriptInteraction = { takeScroll() }
        actions.activityDetails = { [session] runID, activityID in
            try await session.activityDetails(runID: runID, activityID: activityID)
        }
        return actions
    }

    /// An empty reply to a run that has not started yet is not shown.
    private var visibleMessages: [WorkspaceMessageRecord] {
        let runs = session.runsByAssistantMessageID
        return session.messages.filter { $0.role != .assistant || !$0.content.isEmpty || runs[$0.id]?.status != .queued }
    }

    private func openAttachment(_ attachment: SessionMessageAttachment) {
        guard let digest = attachment.contentHash else { return previewError = "This attachment is not on this device." }
        Task {
            do { preview = try await app.library.attachmentURL(contentHash: digest, fileName: attachment.fileName, mimeType: attachment.mimeType) }
            catch { previewError = error.localizedDescription }
        }
    }

    private func loadOlder() {
        guard !isLoadingOlder else { return }
        takeScroll()
        isLoadingOlder = true
        Task {
            _ = await session.loadOlderMessages()
            try? await Task.sleep(for: .milliseconds(300))
            isLoadingOlder = false
        }
    }

    /// The reader acted inside the transcript (opened work, selected text):
    /// new output no longer moves it.
    private func takeScroll() {
        transcriptOwnsScroll = true
        scrollRevision += 1
        scrollState.setNearBottom(false)
    }

    private func contentChanged(_ proxy: ScrollViewProxy) {
        guard !isUserScrolling else { return }
        let action = scrollState.contentChanged(conversationID: session.sessionID, hasMessages: !session.messages.isEmpty,
                                                isPrependingHistory: isLoadingOlder)
        if action != .none { followBottom(proxy) }
    }

    private func showLatest(_ proxy: ScrollViewProxy) {
        transcriptOwnsScroll = false
        scrollRevision += 1
        scrollState.setNearBottom(true)
        followBottom(proxy)
    }

    private func followBottom(_ proxy: ScrollViewProxy) {
        let revision = scrollRevision
        Task { @MainActor in
            await Task.yield()
            guard revision == scrollRevision, !isUserScrolling, !isLoadingOlder else { return }
            scrollState.setNearBottom(true)
            var transaction = Transaction(animation: nil)
            transaction.disablesAnimations = true
            withTransaction(transaction) { proxy.scrollTo(Self.end, anchor: .bottom) }
        }
    }
}

/// Returns to the newest reply, floating over the transcript. Channel chats use it too.
struct LatestReplyButton: View {
    @Environment(\.wovenTheme) private var theme
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            LucideIcon(glyph: .arrowDown, size: 16)
                .foregroundStyle(WovenPalette.foreground)
                .frame(width: 40, height: 40)
                .background {
                    if reduceTransparency {
                        Circle().fill(theme.palette.workspace).overlay(Circle().fill(theme.palette.themeSoft))
                    } else {
                        Circle().fill(.regularMaterial)
                    }
                }
                .overlay(Circle().stroke(theme.palette.border, lineWidth: 0.5))
                .frame(width: 44, height: 44)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .hoverEffect(.lift)
        .accessibilityLabel("Latest reply")
        .accessibilityIdentifier("chat-latest-reply")
    }
}
