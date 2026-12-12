import SwiftUI

/// The rule at the top of a chat that came from another, "Subagent of
/// ‹parent›", "Forked from ‹chat›" or "Side chat of ‹chat›", whose name opens
/// that chat. Always one height, which the transcript counts above its first row.
struct ConversationOrigin: View {
    let label: String
    let originID: String
    @Environment(\.workspaceApplicationModel) private var model
    @Environment(\.openWorkspaceConversation) private var open

    static let height: CGFloat = 16

    /// A chat's origin: the parent of a subagent, or the chat it forks.
    init?(of chat: WorkspaceConversationRecord?) {
        if let id = chat?.parentID {
            self.init(label: "Subagent of", originID: id)
        } else if let id = chat?.forkedFrom {
            self.init(label: "Forked from", originID: id)
        } else if let id = chat?.sideChatOf {
            self.init(label: "Side chat of", originID: id)
        } else {
            return nil
        }
    }

    init(label: String, originID: String) {
        self.label = label
        self.originID = originID
    }

    var body: some View {
        let title = model?.workspace.conversation(id: originID)?.title ?? "another chat"
        ConversationSystemDivider(label: label) {
            Button { open(originID) } label: {
                Text(title)
                    .fontWeight(.medium)
                    .foregroundStyle(WovenPalette.foreground)
                    .lineLimit(1)
            }
            .buttonStyle(.plain)
            .help("Open \(title)")
        }
        .frame(height: Self.height)
    }
}
