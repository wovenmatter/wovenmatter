import SwiftUI

/// The Channels page's list, in the Mac sidebar's order: New channel, the
/// channels outside groups, then the groups. A row opens the channel's main
/// chat; its chevron shows the threads, pinned first and then newest. Thread
/// lists start closed, and a closed row also shows what its threads are doing.
/// The search field above them finds channels and threads as the Mac's does.
struct ChannelsList: View {
    @Bindable var channels: ChannelsStore
    /// A thread's Rename and Delete….
    let menus: HomeMenus
    /// The chat shown beside the list, on iPad.
    let selected: ChannelTarget?
    /// Some machine that can run a new channel is online.
    let canCreate: Bool
    let onNew: () -> Void
    let onOpen: (ChannelTarget) -> Void
    @State private var expanded: Set<String> = []
    @State private var query = ""

    var body: some View {
        VStack(spacing: 0) {
            WovenSearchField(text: $query, prompt: "Search channels")
                .textInputAutocapitalization(.never)
                .accessibilityIdentifier("channels-search")
                .padding(.horizontal, 16)
                .padding(.top, 4)
                .padding(.bottom, 6)
                .frame(maxWidth: 680)
                .frame(maxWidth: .infinity)
            rows(channels.search(query))
        }
    }

    /// Every channel, or what the search found.
    private func rows(_ search: ChannelSearchResults?) -> some View {
        let layout = search?.layout ?? channels.layout
        return ScrollView {
            LazyVStack(alignment: .leading, spacing: 2) {
                if search == nil { newChannelRow }
                ForEach(ChannelsStatusCaption.texts(channels), id: \.self) { status in
                    Text(status)
                        .font(.footnote)
                        .foregroundStyle(WovenPalette.mutedForeground)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.horizontal, 14)
                        .padding(.bottom, 8)
                        .accessibilityIdentifier("channels-status")
                }
                if search?.isEmpty == true {
                    HomeCaption("No channels match")
                        .padding(.horizontal, 4)
                        .accessibilityIdentifier("channels-empty-search")
                }
                // As on the Mac: the channels outside groups, then the groups.
                ForEach(layout.ungrouped) { row in channelRow(row, search) }
                ForEach(layout.groups) { group in
                    Text(group.group.name)
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(WovenPalette.mutedForeground)
                        .padding(.horizontal, 14)
                        .padding(.top, 14)
                        .padding(.bottom, 2)
                        .accessibilityAddTraits(.isHeader)
                    ForEach(group.rows) { row in channelRow(row, search) }
                }
            }
            .frame(maxWidth: 680)
            .frame(maxWidth: .infinity)
            .padding(.horizontal, 8)
            .padding(.top, 4)
            .padding(.bottom, 24)
        }
        .scrollIndicators(.never)
        .scrollDismissesKeyboard(.immediately)
        .task(id: channels.channels.filter { channels.isLive($0.id) }.map(\.id)) { await loadOpenThreads() }
        .accessibilityIdentifier("channels-list")
    }

    // MARK: Rows

    private var newChannelRow: some View {
        Button(action: onNew) {
            HStack(spacing: 12) {
                LucideIcon(glyph: .plus, size: 18).frame(width: 34, height: 34)
                Text("New channel").font(.body)
                Spacer(minLength: 0)
            }
            .padding(.leading, 8)
            .frame(minHeight: 52)
            .contentShape(Rectangle())
        }
        .buttonStyle(HomeRowButtonStyle())
        .foregroundStyle(WovenPalette.foreground)
        .disabled(!canCreate)
        .accessibilityIdentifier("channels-new")
    }

    /// A search shows the threads it found in place of the channel's own list.
    private func channelRow(_ row: ChannelSidebarLayout.Row, _ search: ChannelSearchResults?) -> some View {
        let channel = row.channel
        let found = search?.threads[channel.id]
        let isOpen = search == nil && expanded.contains(channel.id)
        let target = ChannelTarget(machineID: channel.machineID, channelID: channel.id)
        return VStack(alignment: .leading, spacing: 2) {
            ChannelsListRow(glyph: .bot, title: channel.name,
                        trailing: Self.statusLabel(channel, channels: channels),
                        running: channels.isRunning(target) || (!isOpen && channels.isAnyThreadRunning(channelID: channel.id, besides: found ?? [])),
                        waiting: channels.isWaiting(target) || (!isOpen && channels.isAnyThreadWaiting(channelID: channel.id, besides: found ?? [])),
                        unread: channels.isUnread(target) || (!isOpen && channels.isAnyThreadUnread(channelID: channel.id, besides: found ?? [])),
                        expanded: search == nil ? isOpen : nil, selected: selected?.channelID == channel.id && selected?.conversationID == nil,
                        onOpen: { onOpen(target) }, onToggle: { toggle(channel.id) })
                .accessibilityIdentifier("channels-channel-\(channel.id)")
            if isOpen || found != nil {
                let threads = found ?? channels.threads(for: channel.id)
                if threads.isEmpty {
                    ChannelsListNote(text: channels.knownThreads(of: channel.id) == nil ? "Loading threads…" : "No threads yet")
                }
                ForEach(threads) { thread in
                    let target = ChannelTarget(machineID: channel.machineID, channelID: channel.id, conversationID: thread.conversationId)
                    ChannelsThreadRow(title: thread.label, isPinned: thread.isPinned, running: channels.isRunning(target),
                                  waiting: channels.isWaiting(target), unread: channels.isUnread(target),
                                  selected: selected?.channelID == channel.id && selected?.conversationID == thread.conversationId,
                                  onOpen: { onOpen(target) })
                    .contextMenu {
                        Button(thread.isPinned ? "Unpin thread" : "Pin thread") {
                            Task { await channels.setPinned(channelID: channel.id, conversationID: thread.conversationId, pinned: !thread.isPinned) }
                        }
                        .disabled(!channels.isLive(channel.id))
                        menus.thread(target, title: thread.label)
                    }
                    .accessibilityIdentifier("channels-thread-\(channel.id)-\(thread.conversationId)")
                }
            }
        }
    }

    /// As the Mac's row says it.
    @MainActor static func statusLabel(_ channel: ChannelSummary, channels: ChannelsStore) -> String? {
        if let moving = movingLabel(channel, channels: channels) { return moving }
        return switch channel.modelStatus?.kind {
        case .paused: "Out of usage"
        case .fallback: "Fallback"
        case .returned, nil: nil
        }
    }

    /// How far a channel is on its way to another machine; nil while it isn't.
    @MainActor static func movingLabel(_ channel: ChannelSummary, channels: ChannelsStore) -> String? {
        if let move = channels.moving(channel.id) {
            if let sent = move.bytesSent, let total = move.bytesTotal, total > 0 {
                return "Moving \(Int(Double(sent) / Double(total) * 100))%"
            }
            return "Moving…"
        }
        return channel.moving ? "Moving…" : nil
    }

    private func toggle(_ id: String) {
        if expanded.remove(id) == nil {
            expanded.insert(id)
            Task { await channels.loadThreads(channelID: id) }
        }
    }

    private func loadOpenThreads() async {
        for id in expanded where channels.isLive(id) && !channels.hasAskedForThreads(of: id) {
            await channels.loadThreads(channelID: id)
        }
    }
}

/// What keeps the channels' machines from running them, once for each
/// different reason, in the Mac sidebar's words. A machine that is away is
/// named, since it is what is unavailable.
enum ChannelsStatusCaption {
    @MainActor static func texts(_ channels: ChannelsStore) -> [String] {
        var texts: [String] = []
        for machine in channels.channelMachines {
            if let text = text(channels, machine: machine), !texts.contains(text) { texts.append(text) }
        }
        return texts
    }

    /// Why one machine's channels do not answer now; nil while they do.
    @MainActor static func text(_ channels: ChannelsStore, machine: String) -> String? {
        switch channels.state(of: machine) {
        case .ready: nil
        case .starting: "Starting channels…"
        case .off: "Channels are off"
        case .unreachable: "\(channels.displayName(of: machine)) is unavailable"
        case .failed: "Channels could not start"
        }
    }

    /// Why one channel does not answer now; nil while it does.
    @MainActor static func text(_ channels: ChannelsStore, channelID: String) -> String? {
        channels.machineID(of: channelID).flatMap { text(channels, machine: $0) }
    }
}

private struct ChannelsListRow: View {
    let glyph: LucideGlyph
    let title: String
    let trailing: String?
    let running: Bool
    let waiting: Bool
    let unread: Bool
    /// Nil while a search shows only the threads it found: there is no chevron.
    let expanded: Bool?
    let selected: Bool
    let onOpen: () -> Void
    let onToggle: () -> Void
    @Environment(\.wovenTheme) private var theme

    var body: some View {
        HStack(spacing: 0) {
            Button(action: onOpen) {
                HStack(spacing: 12) {
                    LucideIcon(glyph: glyph, size: 18)
                        .frame(width: 34, height: 34)
                        .background(theme.palette.themeSoft, in: Circle())
                    Text(title)
                        .font(.body.weight(unread ? .semibold : .regular))
                        .lineLimit(1)
                    Spacer(minLength: 8)
                    if let trailing {
                        Text(trailing)
                            .font(.footnote)
                            .foregroundStyle(WovenPalette.mutedForeground)
                            .lineLimit(1)
                    }
                    ChannelsRowMarks(running: running, waiting: waiting, unread: unread)
                }
                .padding(.leading, 8)
                .frame(minHeight: 52)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(trailing.map { "\(title), \($0)" } ?? title)
            .accessibilityValue(ChannelsRowMarks.words(running: running, waiting: waiting, unread: unread))
            .accessibilityAddTraits(selected ? .isSelected : [])
            if let expanded {
                Button(action: onToggle) {
                    LucideIcon(glyph: .chevronDown, size: 13)
                        .rotationEffect(.degrees(expanded ? 0 : -90))
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(WovenIconButtonStyle())
                .accessibilityLabel(expanded ? "Hide \(title) threads" : "Show \(title) threads")
            }
        }
        .padding(.trailing, expanded == nil ? 12 : 2)
        .background(selected ? theme.palette.themeSoft : .clear,
                    in: RoundedRectangle(cornerRadius: WovenMetrics.controlRadius, style: .continuous))
        .contentShape(.hoverEffect, RoundedRectangle(cornerRadius: WovenMetrics.controlRadius, style: .continuous))
        .hoverEffect(.highlight)
        .foregroundStyle(WovenPalette.foreground)
    }
}

private struct ChannelsThreadRow: View {
    let title: String
    let isPinned: Bool
    let running: Bool
    let waiting: Bool
    let unread: Bool
    let selected: Bool
    let onOpen: () -> Void
    @Environment(\.wovenTheme) private var theme

    var body: some View {
        Button(action: onOpen) {
            HStack(spacing: 10) {
                LucideIcon(glyph: .messageSquare, size: 15)
                    .foregroundStyle(WovenPalette.mutedForeground)
                Text(title)
                    .font(.subheadline.weight(unread ? .semibold : .regular))
                    .lineLimit(1)
                Spacer(minLength: 8)
                ChannelsRowMarks(running: running, waiting: waiting, unread: unread)
                if isPinned {
                    LucideIcon(glyph: .pin, size: 13)
                        .foregroundStyle(WovenPalette.mutedForeground)
                }
            }
            .padding(.leading, 20)
            .padding(.trailing, 14)
            .frame(minHeight: 44)
            .background(selected ? theme.palette.themeSoft : .clear,
                        in: RoundedRectangle(cornerRadius: WovenMetrics.controlRadius, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .padding(.leading, 34)
        .hoverEffect(.highlight)
        .foregroundStyle(WovenPalette.foreground)
        .accessibilityLabel(isPinned ? "\(title), pinned" : title)
        .accessibilityValue(ChannelsRowMarks.words(running: running, waiting: waiting, unread: unread))
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

/// A row's marks: a turn running or waiting on the person, and something the person has not seen.
private struct ChannelsRowMarks: View {
    let running: Bool
    let waiting: Bool
    let unread: Bool
    @Environment(\.wovenTheme) private var theme

    var body: some View {
        if waiting {
            LucideIcon(glyph: .alertCircle, size: 13).foregroundStyle(theme.palette.themeAccent)
        } else if running {
            ConversationRunningDots()
        }
        if unread { Circle().fill(theme.palette.themeAccent).frame(width: 8, height: 8) }
    }

    static func words(running: Bool, waiting: Bool, unread: Bool) -> String {
        [waiting ? "Waiting for you" : running ? "Running" : nil, unread ? "Unread" : nil].compactMap { $0 }.joined(separator: ", ")
    }
}

private struct ChannelsListNote: View {
    let text: String

    var body: some View {
        Text(text)
            .font(.footnote)
            .foregroundStyle(WovenPalette.mutedForeground)
            .padding(.leading, 74)
            .frame(minHeight: 32)
    }
}
