import SwiftUI

/// A channel's main chat or one of its threads: a page that fills the
/// screen, or on iPad the chat beside the Channels list.
struct ChannelPage: View {
    @Bindable var model: MobileModel
    let target: ChannelTarget
    /// Beside the list on iPad, with its own header; otherwise a pushed page.
    let embedded: Bool
    /// The channel was deleted, here or elsewhere: another can stand beside the list.
    var onDeleted: () -> Void = {}
    @State private var actions = HomeItemActions()
    /// The channel as last listed, which shows until it is certain that it was deleted: as it moves, neither
    /// machine may list it for a moment.
    @State private var last: ChannelSummary?
    @State private var isGone = false

    private var channels: ChannelsStore { model.app.channels }
    private var listed: ChannelSummary? { channels.channels.first { $0.id == target.channelID } }
    private var channel: ChannelSummary? { listed ?? (isGone ? nil : last) }

    var body: some View {
        // Not a Group, which would give its prompts to the chat: that is another view once the channel has
        // moved, and an open prompt would stay on screen with buttons that do nothing.
        ZStack {
            if let channel {
                if channels.isLive(channel.id), channels.onboarding?.needed == true {
                    ChannelPageFrame(title: channel.name, embedded: embedded, actions: { menu }) {
                        ChannelsNotice(glyph: .bot, title: "Finish setting up your channels",
                                   detail: "Choose their model in Settings → Channels in Woven Matter on a Mac.")
                    }
                } else {
                    ChannelChatView(model: model, channel: channel, conversationID: target.conversationID, embedded: embedded, menu: menu)
                        // Another machine's channel has another chat to follow, as on the Mac.
                        .id(ChannelConversationKey(machineID: channel.machineID, channelID: channel.id, conversationID: target.conversationID))
                }
            } else {
                ChannelPageFrame(title: "Channels", embedded: embedded) {
                    if isGone {
                        ChannelsNotice(glyph: .bot, title: "This channel was deleted",
                                   detail: "Restore it from Settings → Channels on a Mac, or choose another channel.")
                    } else {
                        Text("Loading…").font(.callout).foregroundStyle(WovenPalette.mutedForeground)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                }
            }
        }
        // A thread deleted here or on another machine: back to where it was opened from.
        .onChange(of: channels.isDeleted(target), initial: true) { _, deleted in
            guard deleted else { return }
            // Before the page goes: a question left open would stay on screen without it.
            actions.dropChannelQuestions()
            if !embedded { Task { model.removeChannelChat(target) } }
        }
        .onChange(of: listed, initial: true) { _, listed in
            guard let listed else { return }
            last = listed
            isGone = false
        }
        // A channel deleted from this page closes it. Deleted elsewhere, the page says so.
        .task(id: [listed == nil && channels.hasLoadedChannels, actions.deletedChannelID != nil]) {
            guard listed == nil, channels.hasLoadedChannels else { return }
            while actions.deletedChannelID != target.channelID, !(await model.app.isGone(channelID: target.channelID)) {
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
            }
            guard !Task.isCancelled else { return }
            actions.dropChannelQuestions()
            isGone = true
            if actions.deletedChannelID == target.channelID { model.removeChannel(target.channelID) }
            onDeleted()
        }
        .homeItemPrompts(actions, model: model)
        // A provider connected on the Mac ends first-run setup here.
        .task(id: target.channelID) { await channels.refreshOnboarding() }
    }

    private var menu: ChannelPageMenu { ChannelPageMenu(model: model, actions: actions, target: target, channel: channel) }
}

/// The page's "…" menu, a chat's for channels: the main chat's has the channel's actions, a thread's
/// has those its row has. A view of its own, so a reply being written doesn't redraw it.
struct ChannelPageMenu: View {
    let model: MobileModel
    let actions: HomeItemActions
    let target: ChannelTarget
    let channel: ChannelSummary?

    private var channels: ChannelsStore { model.app.channels }

    var body: some View {
        Menu {
            let menus = HomeMenus(model: model, actions: actions)
            if let id = target.conversationID {
                let thread = channels.threads(for: target.channelID).first { $0.conversationId == id }
                let title = thread?.label ?? "Untitled thread"
                menus.threadPin(target, title: title, isPinned: thread?.isPinned == true)
                menus.thread(target, title: title)
            } else if let channel {
                menus.channel(channel)
            }
        } label: {
            Image(systemName: "ellipsis").frame(minWidth: 44, minHeight: 44)
        }
        .accessibilityLabel(target.conversationID == nil ? "Channel actions" : "Thread actions")
        .accessibilityIdentifier("channel-actions")
    }
}

/// A page's header: the shared detail header when pushed, its own row when
/// it sits beside the list on iPad.
struct ChannelPageFrame<Content: View, Actions: View>: View {
    let title: String
    var subtitle: String? = nil
    /// An untitled thread's placeholder name.
    var titleIsPlaceholder = false
    let embedded: Bool
    @ViewBuilder var actions: () -> Actions
    @ViewBuilder var content: () -> Content

    init(title: String, subtitle: String? = nil, titleIsPlaceholder: Bool = false, embedded: Bool,
         @ViewBuilder actions: @escaping () -> Actions, @ViewBuilder content: @escaping () -> Content) {
        self.title = title
        self.subtitle = subtitle
        self.titleIsPlaceholder = titleIsPlaceholder
        self.embedded = embedded
        self.actions = actions
        self.content = content
    }

    var body: some View {
        if embedded {
            VStack(spacing: 0) {
                HStack(spacing: 8) {
                    titleBlock
                    Spacer(minLength: 8)
                    HStack(spacing: 4) { actions() }
                        .buttonStyle(WovenIconButtonStyle())
                }
                .padding(.horizontal, 16)
                .padding(.top, 4)
                .padding(.bottom, 6)
                content()
            }
        } else {
            content()
                .mobileDetailHeader(title: title, subtitle: subtitle, actions: actions)
        }
    }

    private var titleBlock: some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(title)
                .font(.headline)
                .foregroundStyle(titleIsPlaceholder ? WovenPalette.mutedForeground : WovenPalette.foreground)
                .lineLimit(1)
            if let subtitle {
                Text(subtitle).font(.caption).foregroundStyle(WovenPalette.mutedForeground).lineLimit(1)
            }
        }
        .frame(minHeight: 44)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isHeader)
        .accessibilityIdentifier("channel-page-title")
    }
}

extension ChannelPageFrame where Actions == EmptyView {
    init(title: String, embedded: Bool, @ViewBuilder content: @escaping () -> Content) {
        self.init(title: title, embedded: embedded, actions: { EmptyView() }, content: content)
    }
}

/// A calm page in place of a conversation: its mark, a title and one line.
struct ChannelsNotice: View {
    let glyph: LucideGlyph
    let title: String
    var detail: String? = nil

    var body: some View {
        VStack(spacing: 0) {
            ZStack {
                Circle().fill(WovenPalette.primaryFill).frame(width: 56, height: 56)
                LucideIcon(glyph: glyph, size: 22).foregroundStyle(WovenPalette.primaryForeground)
            }
            .accessibilityHidden(true)
            Text(title)
                .font(.headline)
                .multilineTextAlignment(.center)
                .padding(.top, 16)
            if let detail {
                Text(detail)
                    .font(.subheadline)
                    .foregroundStyle(WovenPalette.mutedForeground)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: 360)
                    .padding(.top, 4)
            }
        }
        .padding(.horizontal, 24)
        .frame(maxWidth: .infinity)
        .padding(.vertical, 64)
        .frame(maxHeight: .infinity)
        .accessibilityElement(children: .combine)
    }
}
