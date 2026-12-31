import SwiftUI
import WovenProtocol

/// A subagent's card, or a compact row for a question, a stop notice or
/// a report from an independently managed chat.
struct ConversationSubagentNotice: View {
    let notice: Notice
    /// A channel chat's reports, which its cards fall back on. A card there opens only a session that is still there.
    var reports: [String: ChannelMessageSender]?
    @Environment(\.workspaceApplicationModel) private var model
    @Environment(\.openWorkspaceConversation) private var open
    @Environment(\.startedSessionNoun) private var noun

    var body: some View {
        VStack(alignment: .leading, spacing: ConversationMetrics.rowGap) {
            ForEach(notice.subagents ?? [], id: \.sessionID) { mark in
                if notice.kind == .subagentStarted {
                    ConversationSubagentCard(summary: SubagentSummary(mark.sessionID, started: mark, report: reports?[mark.sessionID], in: model, noun: noun),
                                             opens: reports == nil || model?.workspace.conversation(id: mark.sessionID) != nil)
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
