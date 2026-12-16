import SwiftUI

/// The rule at the top of a subagent's chat, "Subagent of ‹parent›", whose
/// parent's name opens the parent. Always one height, which the transcript
/// counts above its first row.
struct ConversationSubagentOrigin: View {
    let parentID: String
    @Environment(\.workspaceApplicationModel) private var model
    @Environment(\.openWorkspaceConversation) private var open

    static let height: CGFloat = 16

    var body: some View {
        let title = (model?.workspace.conversation(id: parentID) ?? model?.workspace.channelChat(id: parentID))?.title ?? "another chat"
        ConversationSystemDivider(label: "Subagent of") {
            Button { open(parentID) } label: {
                Text(title)
                    .fontWeight(.medium)
                    .foregroundStyle(WovenPalette.foreground)
                    .lineLimit(1)
            }
            .buttonStyle(.plain)
            .help("Open the chat that started this one")
        }
        .frame(height: Self.height)
    }
}
