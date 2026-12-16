import SwiftUI

/// The Inbox tab. A chat or a channel's page opens on this tab's stack.
struct InboxTab: View {
    @Bindable var model: MobileModel

    var body: some View {
        InboxList(model: model, onOpenChat: { model.open(sessionID: $0) }, onOpenChannel: { model.open(channel: $0) })
    }
}
