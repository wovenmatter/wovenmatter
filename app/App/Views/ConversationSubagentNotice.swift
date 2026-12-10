import SwiftUI
import WovenProtocol

/// A notice about the chat's subagents (`Notice.subagents`): the card of one
/// it started, as it stands now, or a compact row for each one that
/// finished, needs input or was stopped, with Open.
struct ConversationSubagentNotice: View {
    let message: WorkspaceMessageRecord
    @Environment(\.workspaceApplicationModel) private var model
    @Environment(\.openWorkspaceConversation) private var open

    var body: some View {
        VStack(alignment: .leading, spacing: ConversationMetrics.rowGap) {
            ForEach(message.notice?.subagents ?? [], id: \.sessionID) { mark in
                if message.notice?.kind == .subagentStarted {
                    ConversationSubagentCard(summary: SubagentSummary(mark.sessionID, started: mark, in: model))
                } else {
                    row(mark)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func row(_ mark: SubagentMark) -> some View {
        let title = model?.workspace.conversation(id: mark.sessionID)?.title ?? "A subagent"
        return HStack(spacing: ConversationMetrics.labelGap) {
            LucideIcon(glyph: .gitBranch, size: 12)
            (Text(title).fontWeight(.medium) + Text(" " + Self.words(mark.outcome)))
                .lineLimit(1)
            ConversationTextButton("Open") { open(mark.sessionID) }
                .help("Open this subagent")
        }
        .font(.system(size: 12))
        .foregroundStyle(WovenPalette.mutedForeground)
    }

    static func words(_ outcome: SubagentMark.Outcome?) -> String {
        switch outcome {
        case .failed: "failed"
        case .stopped: "stopped"
        case .interrupted: "was cut off"
        case .question: "needs input"
        case .unreachable: "could not be reached"
        case .finished, nil: "finished"
        }
    }
}
