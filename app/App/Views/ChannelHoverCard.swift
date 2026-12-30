import AppKit
import SwiftUI
import WovenProtocol

/// Which channel chat a row's hover card is about: a channel's main chat or one of its threads.
struct ChannelHoverDetails {
    let target: ChannelTarget
    /// The name on the row, in full.
    let title: String
    /// The row stands for the channel's hidden threads too, so the last message can be theirs.
    var includesThreads = false
    /// The row stands for the timers of the channel's threads too, besides these, which have rows
    /// of their own; nil when it shows only its own chat's.
    var timersBesides: [ChannelThread]? = nil

    var id: String { "channel:\(target.channelID):\(target.conversationID.map(String.init) ?? "main")" }
}

/// Hover pop-out for a channel's or thread's row, as `ConversationHoverCard` is for a chat's.
/// It reads the rest when it shows, so a list draws its rows without it.
struct ChannelHoverCard: View {
    @Environment(\.workspaceApplicationModel) private var model
    let details: ChannelHoverDetails

    var body: some View {
        let target = details.target
        let channels = model?.channels
        let channel = channels?.channels.first { $0.id == target.channelID }
        let group = channel?.groupId.flatMap { id in channels?.groups.first { $0.id == id } }
        let machine = channels?.machine(target.machineID)
        let chat = model?.workspace.channelChat(id: channels?.sessionID(for: target))
        let last = details.includesThreads ? channels?.lastMessage(channelID: target.channelID, includingThreads: true) : nil
        let preview = last?.text ?? ConversationMarkdownDocument.preview(chat?.lastMessagePreview ?? "", limit: 160)
        let time = shortTime(last?.at ?? chat?.lastMessageAt)
        VStack(alignment: .leading, spacing: 10) {
            Text(details.title)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(WovenPalette.foreground)
                .fixedSize(horizontal: false, vertical: true)

            VStack(alignment: .leading, spacing: 7) {
                if let group { HoverCardRow(icon: .folder, text: group.name) }
                HoverCardRow(icon: ChannelIcon.glyph(channels?.icon(of: target.channelID)),
                             text: target.conversationID == nil ? "Channel" : "Thread in \(channel?.name ?? "a channel")")
                HoverCardRow(icon: (machine?.isThisMachine == false ? ConversationLocationKind.otherMachine : .thisMachine).glyph,
                             text: machine?.name ?? "Unknown")
            }

            ActiveTimersLabel(count: model?.activeTimers(
                channelID: target.channelID, conversationID: target.conversationID,
                includingThreads: details.timersBesides != nil, besides: details.timersBesides ?? []) ?? 0)

            if !preview.isEmpty {
                Divider().opacity(0.35)
                Text(preview)
                    .font(.system(size: 11.5))
                    .foregroundStyle(WovenPalette.mutedForeground)
                    .lineLimit(3)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if !time.isEmpty {
                Text(time)
                    .font(.system(size: 10.5))
                    .foregroundStyle(WovenPalette.mutedForeground.opacity(0.9))
            }
        }
        .padding(14)
        .frame(width: 260, alignment: .leading)
    }
}

/// Whether a hover card may open now: no button is held, no menu is open over the row, and no
/// sidebar popover or question holds cards back (`holdsHoverCards`).
@MainActor enum HoverCardPointer {
    fileprivate static var holds: Set<UUID> = []
    static var isFree: Bool {
        NSEvent.pressedMouseButtons == 0 && RunLoop.main.currentMode != .eventTracking && holds.isEmpty
    }
}

private struct HoverCardHold: ViewModifier {
    let active: Bool
    @State private var id = UUID()

    func body(content: Content) -> some View {
        content
            .onChange(of: active, initial: true) { _, active in
                if active { HoverCardPointer.holds.insert(id) } else { HoverCardPointer.holds.remove(id) }
            }
            .onDisappear { HoverCardPointer.holds.remove(id) }
    }
}

extension View {
    /// No hover card opens while `active`: a popover or question of this view is open.
    func holdsHoverCards(while active: Bool) -> some View { modifier(HoverCardHold(active: active)) }
}

/// Shows a channel row's card once the pointer has rested on it, as a chat's row does.
struct ChannelHoverPreview: ViewModifier {
    let details: ChannelHoverDetails
    /// The pointer is on the row, off its chevron, and has not opened it since it came.
    let resting: Bool
    @Binding var isPresented: Bool
    @State private var delay: Task<Void, Never>?

    func body(content: Content) -> some View {
        content
            .onChange(of: resting) { _, resting in
                dismiss()
                guard resting else { return }
                delay = Task { @MainActor in
                    // The 60 and 440 a chat's row waits (`readAheadAfterHover`).
                    try? await Task.sleep(for: .milliseconds(500))
                    guard !Task.isCancelled, HoverCardPointer.isFree else { return }
                    isPresented = true
                }
            }
            .background {
                ConversationPopover(isPresented: $isPresented) { ChannelHoverCard(details: details) }
            }
            .onDisappear(perform: dismiss)
            .onReceive(NotificationCenter.default.publisher(for: .sidebarDragBegan)) { _ in dismiss() }
    }

    private func dismiss() {
        delay?.cancel()
        delay = nil
        if isPresented { isPresented = false }
    }
}
