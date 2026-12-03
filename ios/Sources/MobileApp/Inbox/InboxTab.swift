import SwiftUI

/// The Inbox tab: its title with New Chat at the trailing edge, over the
/// Inbox list. A chat or a bot's page opens on this tab's stack.
struct InboxTab: View {
    @Bindable var model: MobileModel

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
            InboxList(model: model, onOpenChat: { model.open(sessionID: $0) }, onOpenBot: { model.open(bot: $0) })
        }
    }
}
