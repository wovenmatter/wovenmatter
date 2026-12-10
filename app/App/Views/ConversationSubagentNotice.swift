import SwiftUI
import WovenProtocol

/// A notice about the chat's subagents (`WorkspaceMessageRecord.subagents`):
/// the card of one it started, as it stands now, or a compact row for each
/// one that finished, needs input or was stopped, with Open.
struct ConversationSubagentNotice: View {
    let message: WorkspaceMessageRecord
    @Environment(\.workspaceApplicationModel) private var model
    @Environment(\.openWorkspaceConversation) private var open

    var body: some View {
        VStack(alignment: .leading, spacing: ConversationMetrics.rowGap) {
            ForEach(message.subagents, id: \.sessionID) { mark in
                if message.notice?.kind == .subagentStarted {
                    ConversationSubagentRow(child: card(mark))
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
        case .approval: "needs approval"
        case .unreachable: "could not be reached"
        case .finished, nil: "finished"
        }
    }

    /// The card's subagent as it stands: its own row and its owner's run state
    /// now, else the newest outcome the chat has of it. Nothing is said of
    /// where it stands while its machine is out of reach.
    private func card(_ mark: SubagentMark) -> AgentRunSubagent {
        let chat = model?.workspace.conversation(id: mark.sessionID)
        let reachable = chat.flatMap { try? model?.workspace.server(for: $0.machineID) } != nil
        let state: String? = switch chat?.activity {
        case .working?: "running"
        case .blocked?: "blocked"
        case _ where !reachable: nil
        default:
            switch mark.outcome {
            case .failed?: "failed"
            case .stopped?, .interrupted?: "stopped"
            default: "completed"
            }
        }
        var child = AgentRunSubagent(
            id: mark.sessionID, name: chat?.title, task: nil, modelID: chat?.model ?? mark.model, provider: nil,
            connectionID: nil, connectionLabel: nil, accessKind: nil, thinking: chat?.thinking ?? mark.thinking,
            state: state, executionStatus: nil, result: nil, detail: nil, activity: nil, history: nil)
        child.session = AgentRunSubagent.WovenSession(
            id: mark.sessionID, runtime: chat?.runtime ?? mark.runtime, permission: chat?.permission ?? mark.permission,
            awaiting: chat?.awaiting, startedAt: message.createdAt, endedAt: chat?.lastMessageAt,
            preview: chat?.lastMessagePreview)
        return child
    }
}
