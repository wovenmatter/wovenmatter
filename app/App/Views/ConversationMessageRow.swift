#if os(macOS)
import AppKit
#else
import UIKit
#endif
import SwiftUI
import WovenProtocol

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
    var heldRowMoved: (String, CGFloat) -> Void = { _, _ in }
    var transcriptInteraction: @MainActor () -> Void = {}
    #if os(macOS)
    var cite: @MainActor (ConversationCitation) -> Void = { _ in }
    #endif
    var activityDetails: @MainActor (_ runID: String, _ activityID: String) async throws -> AgentRunActivity? = { _, _ in nil }
    /// The view is not shown: its actions are let go, and none are set until it shows again.
    private(set) var isRetired = false

    func retire() {
        isRetired = true
        openAttachment = { _ in }
        continueSession = {}
        heldRowMoved = { _, _ in }
        transcriptInteraction = {}
        #if os(macOS)
        cite = { _ in }
        #endif
        activityDetails = { _, _ in nil }
    }

    func reinstate() { isRetired = false }

    /// The two the transcript's environment carries, each made once, so the
    /// views reading them see the same closure on every pass.
    private(set) lazy var forwardedInteraction: @MainActor () -> Void = { [weak self] in
        self?.transcriptInteraction()
    }
    #if os(macOS)
    private(set) lazy var forwardedCite: @MainActor (ConversationCitation) -> Void = { [weak self] citation in
        self?.cite(citation)
    }
    #endif
    private(set) lazy var forwardedActivityDetails: @MainActor (_ runID: String, _ activityID: String) async throws
        -> AgentRunActivity? = { [weak self] runID, activityID in
            try await self?.activityDetails(runID, activityID)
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

    @State private var visibleTurn = AssistantTurnDisplays.VisibleTurn()

    /// The same data draws the same row: a pass of the transcript for its
    /// scroll or layout leaves the row as it is.
    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.message == rhs.message && lhs.run == rhs.run && lhs.activities == rhs.activities && lhs.layout == rhs.layout
            && lhs.offersContinue == rhs.offersContinue && lhs.actions === rhs.actions
    }

    private var isStreaming: Bool {
        AssistantStreamingText.isStreaming(messageStatus: message.status, runStatus: run?.status)
    }

    /// A reply can start with a progress note. Show the same saved end
    /// time used to measure how long the turn ran, even if it stopped or failed.
    private var replyTime: Date { run?.completedAt ?? message.createdAt }

    /// While its turn runs with its work folded, the agent's newest note stays
    /// where the reply goes until the next one takes its place. With the work
    /// open, the note shows in its place in the work instead.
    private var keepsLatestNote: Bool {
        guard let run, run.status == .running else { return false }
        let key = ConversationTranscriptState.disclosureKey(runID: run.id, itemID: "turn:running")
        return transcriptState?.isExpanded(key) != true
    }

    var body: some View {
        #if os(macOS)
        if let notice = message.notice, notice.subagents?.isEmpty == false {
            ConversationSubagentNotice(notice: notice)
        } else if message.role == .system, message.notice?.kind == .harnessSwitched, let notice = message.notice {
            HarnessHandoffDivider(notice: notice)
        } else if message.role == .system, message.notice?.kind == .modelChanged, let notice = message.notice {
            ModelChangeDivider(notice: notice)
        } else {
            row
        }
        #else
        row
        #endif
    }

    @ViewBuilder
    private var row: some View {
        if message.role == .system, let notice = message.notice,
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
                    #if os(macOS)
                    ConversationMessageActions(text: text, createdAt: message.createdAt)
                    #endif
                }
            }
            .fixedSize(horizontal: false, vertical: true)
            #if os(macOS)
            .conversationMessageHover()
            #endif
        } else {
            assistantTurn(AssistantTurnDisplays.display(
                sessionID: message.conversationID, messageID: message.id, content: message.content,
                isStreaming: isStreaming, keepsLatestNote: keepsLatestNote, records: activities, visible: visibleTurn))
        }
    }

    /// The display is worked out once for each change of the reply or its
    /// run's records, and shared by every part.
    @ViewBuilder
    private func assistantTurn(_ display: AssistantTurnDisplay) -> some View {
        let reply = display.reply
        // Text the work transcript leaves to the response below it.
        let hasResponseText = display.hasResponseText
        // The files the agent handed back show with the reply, even one with no words (on a Mac).
        #if os(macOS)
        let handedFiles = message.attachments.compactMap(\.attachment)
        #else
        let handedFiles: [Attachment] = []
        #endif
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
                #if os(macOS)
                // The harness and model the turn ran with, or runs with.
                if let ran = run?.ran {
                    HarnessModelLabel(stamp: ran, size: 11)
                        .font(.system(size: 11.5))
                        .foregroundStyle(WovenPalette.mutedForeground)
                        .padding(.bottom, ConversationMetrics.labelGap)
                }
                #endif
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
                    response(reply, hasResponseText: hasResponseText, handedFiles: handedFiles)
                    // Copy takes the whole answer: the visual replies' text above the reply's.
                    .environment(\.conversationCopyLead, Self.copyLead(visualKeys))
                } else if !hasResponseText, let run, run.status != .running, !visualKeys.isEmpty {
                    // An answer that is only a visual reply can be copied too:
                    // the page's readable text, from the same action row.
                    #if os(macOS)
                    ConversationMessageActions(text: nil, createdAt: replyTime)
                        .environment(\.conversationCopyLead, Self.copyLead(visualKeys))
                        .padding(.top, ConversationMetrics.entryGap)
                    #else
                    ConversationVisualReplyCopyButton(keys: visualKeys)
                        .frame(minHeight: ConversationMetrics.actionRowHeight)
                        // Its hover box reaches past the row; the gap keeps it clear of the page.
                        .padding(.top, ConversationMetrics.entryGap)
                    #endif
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            Spacer(minLength: 0)
        }
        .fixedSize(horizontal: false, vertical: true)
        #if os(macOS)
        .conversationMessageHover()
        #endif
    }

    private func response(_ reply: String, hasResponseText: Bool, handedFiles: [Attachment]) -> ConversationResponse {
        let isCut = !isStreaming && (run?.status == .cancelled || run?.status == .failed)
        // The running turn's dots, under the text it is writing.
        let showsRunningDots = run?.status == .running && hasResponseText
        #if os(macOS)
        return ConversationResponse(
            content: reply,
            isStreaming: isStreaming,
            isCut: isCut,
            showsRunningDots: showsRunningDots,
            fileRow: ConversationFileRow(messageID: message.libraryItemID) { [actions, libraryItemID = message.libraryItemID] source in
                try await actions.resolveFile(libraryItemID, source)
            },
            handedFiles: handedFiles,
            createdAt: replyTime
        )
        #else
        return ConversationResponse(content: reply, isStreaming: isStreaming, isCut: isCut, showsRunningDots: showsRunningDots,
                                    createdAt: replyTime)
        #endif
    }
}

struct ConversationUserMessage: View {
    let content: String
    let attachments: [SessionMessageAttachment]
    let references: [SessionMessageReference]
    var onOpenAttachment: ((SessionMessageAttachment) -> Void)? = nil
    /// Images show as pictures on a Mac; other files, and images it cannot fetch, as chips. A phone shows chips.
    private var images: [Attachment] {
        #if os(macOS)
        attachments.compactMap { attachment in
            guard attachment.kind == .image, let digest = attachment.contentHash else { return nil }
            return Attachment(name: attachment.fileName, mimeType: attachment.mimeType, digest: digest, size: attachment.sizeBytes)
        }
        #else
        []
        #endif
    }

    private var files: [SessionMessageAttachment] {
        #if os(macOS)
        attachments.filter { $0.kind != .image || $0.contentHash == nil }
        #else
        attachments
        #endif
    }

    var body: some View {
        ConversationUserBubble(content: content, hasAttachments: !attachments.isEmpty || !references.isEmpty) {
            #if os(macOS)
            if !images.isEmpty { ConversationAttachmentImages(images: images) }
            #endif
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

#if os(iOS)
/// Copy for an answer that is only a visual reply on a phone: the page's
/// readable text, with the reply's own quiet Copy look.
struct ConversationVisualReplyCopyButton: View {
    let keys: [String]
    @State private var copied = false

    var body: some View {
        Button(action: copy) {
            Image(systemName: copied ? "checkmark" : "doc.on.doc")
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(WovenPalette.foreground.opacity(0.72))
                // The hover box of the other icon buttons (the panel buttons).
                .frame(width: ConversationMetrics.iconButtonBox, height: ConversationMetrics.iconButtonBox)
                .contentShape(Rectangle())
        }
        .buttonStyle(WovenIconButtonStyle())
        // It takes the action row's height in the layout, its hover box
        // reaching past it, and its glyph lines up with the text edge.
        .padding(.vertical, -(ConversationMetrics.iconButtonBox - ConversationMetrics.actionRowHeight) / 2)
        .padding(.leading, -(ConversationMetrics.iconButtonBox - 13) / 2)
        .help("Copy complete response")
        .accessibilityLabel(copied ? "Response copied" : "Copy response")
    }

    private func copy() {
        let press = ConversationVisualReplyText.press()
        Task { @MainActor in
            guard let text = await ConversationVisualReplyText.text(of: keys),
                  ConversationVisualReplyText.claim(press) else { return }
            UIPasteboard.general.string = text
            copied = true
        }
    }
}
#endif
