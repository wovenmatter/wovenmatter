import SwiftUI

/// The shared work lane for channel chats. Only the channel's words go into the fold;
/// the native message rows keep their actions, thread links, files and visual replies.
struct ChannelTurnView<Message: View>: View {
    let turn: ChannelTurn
    @Binding var expanded: Set<ChannelTurn.ID>
    @ViewBuilder let message: (ChannelDisplayEntry) -> Message
    @Environment(\.conversationTranscriptInteraction) private var interaction

    private var disclosure: Binding<Bool> {
        Binding(get: { expanded.contains(turn.id) }, set: { open in
            interaction()
            if open { expanded.insert(turn.id) } else { expanded.remove(turn.id) }
        })
    }

    private var status: RunStatus {
        if turn.isRunning { return .running }
        if turn.messages.last?.error != nil { return .failed }
        if turn.messages.last?.isStopped == true || turn.messages.isEmpty { return .cancelled }
        return .completed
    }

    private var presentation: ConversationWorkPresentation {
        let elapsed = turn.startedAt.flatMap { start in turn.messages.last?.createdAt.timeIntervalSince(start) }
        return ConversationWorkPresentation(startedAt: turn.startedAt, completedDuration: elapsed.map(formattedRunDuration))
    }

    var body: some View {
        if case .user = turn.id, let notice = turn.messages.first, notice.isNotice {
            ChannelNoticeRow(text: notice.text).id(notice.id)
        } else if case .user = turn.id, let user = turn.messages.first {
            message(user).id(user.id)
        } else if case .published = turn.id {
            VStack(alignment: .leading, spacing: ConversationMetrics.entryGap) { messages }
                .frame(maxWidth: .infinity, alignment: .leading)
        } else {
            let open = disclosure.wrappedValue
            VStack(alignment: .leading, spacing: ConversationMetrics.entryGap) {
                ConversationWorkHeader(id: "channel:\(turn.id)", status: status, presentation: presentation,
                                       expansion: turn.commentary.isEmpty ? nil : disclosure,
                                       expandedHint: "Shows this turn's progress messages")
                if open {
                    Divider()
                    ForEach(turn.commentary) { note in
                        message(note).padding(.leading, ConversationMetrics.textInset).id(note.id)
                    }
                }
                messages
                if turn.isRunning {
                    VStack(alignment: .leading, spacing: ConversationMetrics.labelGap) {
                        if let text = turn.liveText(expanded: open) {
                            ConversationResponse(content: text, isStreaming: true, showsCopyButton: false)
                        }
                        ConversationRunningDots()
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var messages: some View {
        ForEach(turn.messages) { entry in
            // A stop or clean finish without words sets the header only.
            if !entry.text.isEmpty || entry.isPublication || entry.error != nil {
                message(entry).id(entry.id)
                    // A started session is as far from what follows as a chat's row is.
                    .padding(.bottom, entry.sessions.isEmpty || (!turn.isRunning && entry.id == turn.messages.last?.id)
                        ? 0 : ConversationMetrics.turnGap - ConversationMetrics.entryGap)
            }
        }
    }
}

/// Woven's own line about the chat, as a chat shows its notices.
private struct ChannelNoticeRow: View {
    let text: String

    var body: some View {
        HStack(spacing: ConversationMetrics.labelGap) {
            Image(systemName: "info.circle")
            Text(text).lineLimit(1)
        }
        .font(.system(size: 12))
        .foregroundStyle(WovenPalette.mutedForeground)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// Between Send and the runtime accepting the input, before there is a clock.
struct ChannelPendingWork: View {
    var body: some View {
        VStack(alignment: .leading, spacing: ConversationMetrics.entryGap) {
            ConversationWorkHeader(id: "channel:pending", status: .running, presentation: nil)
            ConversationRunningDots()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
