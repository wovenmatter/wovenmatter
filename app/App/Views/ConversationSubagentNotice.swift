import SwiftUI
import WovenProtocol

/// A subagent's card, or a compact row for a question, a stop notice or
/// a report from an independently managed chat.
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
        return WorkspaceSessionOutcomeRow(title: title, outcome: mark.outcome, help: "Open this subagent") { open(mark.sessionID) }
    }
}
