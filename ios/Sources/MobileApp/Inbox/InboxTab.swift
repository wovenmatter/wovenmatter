import SwiftUI

/// The Inbox: every chat, newest first, with New Chat at the trailing edge
/// of its header. A chat opens on this tab's stack.
struct InboxTab: View {
    @Bindable var model: MobileModel

    private var places: FolderPlaces { FolderPlaces(model: model) }

    var body: some View {
        VStack(spacing: 0) {
            TabRootHeader(title: "Inbox") {
                Menu {
                    NewChatMenuItems(model: model)
                } label: {
                    LucideIcon(glyph: .squarePen, size: 20).frame(width: 44, height: 44)
                }
                .accessibilityLabel("New Chat")
                .accessibilityIdentifier("inbox-new-chat")
            }
            List {
                let chats = self.chats
                if model.app.workspace.workspaceOverview != nil && chats.isEmpty {
                    FolderCaption("No chats yet").folderRow().accessibilityIdentifier("inbox-empty")
                }
                ForEach(chats) { chat in
                    FolderChatRow(conversation: chat, subtitle: places.place(of: chat)) { model.open(sessionID: chat.id) }
                        .folderRow()
                }
            }
            .folderList()
            .refreshable { await model.app.workspace.refresh() }
            .accessibilityIdentifier("inbox-list")
        }
    }

    /// The chats not archived, newest first.
    private var chats: [WorkspaceConversationRecord] {
        (model.app.workspace.workspaceOverview?.conversations ?? [])
            .filter { !$0.isArchived }
            .sorted { ($0.lastMessageAt ?? .distantPast, $0.id) > ($1.lastMessageAt ?? .distantPast, $1.id) }
    }
}
