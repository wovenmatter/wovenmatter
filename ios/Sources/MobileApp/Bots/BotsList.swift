import SwiftUI

/// The Channels page's list, in the Mac sidebar's order: New channel, the
/// channels outside groups, then the groups. A row opens the channel's main
/// chat; its chevron shows the threads, pinned first and then newest. Thread
/// lists start closed, and a closed row also shows what its threads are doing.
struct BotsList: View {
    @Bindable var bots: BotsStore
    /// The chat shown beside the list, on iPad.
    let selected: BotTarget?
    /// Some machine that can run a new channel is online.
    let canCreate: Bool
    let onNew: () -> Void
    let onOpen: (BotTarget) -> Void
    @State private var expanded: Set<String> = []

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 2) {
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
                .accessibilityIdentifier("bots-new")
                ForEach(BotsStatusCaption.texts(bots), id: \.self) { status in
                    Text(status)
                        .font(.footnote)
                        .foregroundStyle(WovenPalette.mutedForeground)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.horizontal, 14)
                        .padding(.bottom, 8)
                        .accessibilityIdentifier("bots-status")
                }
                // As on the Mac: the channels outside groups, then the groups.
                ForEach(bots.layout.ungrouped) { row in botRow(row) }
                ForEach(bots.layout.groups) { group in
                    Text(group.group.name)
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(WovenPalette.mutedForeground)
                        .padding(.horizontal, 14)
                        .padding(.top, 14)
                        .padding(.bottom, 2)
                        .accessibilityAddTraits(.isHeader)
                    ForEach(group.rows) { row in botRow(row) }
                }
            }
            .frame(maxWidth: 680)
            .frame(maxWidth: .infinity)
            .padding(.horizontal, 8)
            .padding(.top, 4)
            .padding(.bottom, 24)
        }
        .scrollIndicators(.never)
        .task(id: bots.bots.filter { bots.isLive($0.id) }.map(\.id)) { await loadOpenThreads() }
        .accessibilityIdentifier("bots-list")
    }

    // MARK: Rows

    private func botRow(_ row: PiBotSidebarLayout.Row) -> some View {
        let bot = row.bot
        let isOpen = expanded.contains(bot.id)
        let target = BotTarget(machineID: bot.machineID, botID: bot.id)
        return VStack(alignment: .leading, spacing: 2) {
            BotsListRow(glyph: .bot, title: bot.name,
                        trailing: Self.statusLabel(bot, bots: bots),
                        running: bots.isRunning(target) || (!isOpen && bots.isAnyThreadRunning(botID: bot.id)),
                        unread: bots.isUnread(target) || (!isOpen && bots.isAnyThreadUnread(botID: bot.id)),
                        expanded: isOpen, selected: selected?.botID == bot.id && selected?.conversationID == nil,
                        onOpen: { onOpen(target) }, onToggle: { toggle(bot.id) })
                .accessibilityIdentifier("bots-bot-\(bot.id)")
            if isOpen {
                let threads = bots.threads(for: bot.id)
                if threads.isEmpty {
                    BotsListNote(text: bots.threadsByBot[bot.id] == nil ? "Loading threads…" : "No threads yet")
                }
                ForEach(threads) { thread in
                    let target = BotTarget(machineID: bot.machineID, botID: bot.id, conversationID: thread.conversationId)
                    BotsThreadRow(title: thread.label, isPinned: thread.isPinned, running: bots.isRunning(target),
                                  unread: bots.isUnread(target),
                                  selected: selected?.botID == bot.id && selected?.conversationID == thread.conversationId,
                                  canPin: bots.isLive(bot.id), onOpen: { onOpen(target) }) {
                        Task { await bots.setPinned(botID: bot.id, conversationID: thread.conversationId, pinned: !thread.isPinned) }
                    }
                    .accessibilityIdentifier("bots-thread-\(bot.id)-\(thread.conversationId)")
                }
            }
        }
    }

    /// As the Mac's row says it.
    @MainActor static func statusLabel(_ bot: PiBotSummary, bots: BotsStore) -> String? {
        if let move = bots.moving(bot.id) {
            if let sent = move.bytesSent, let total = move.bytesTotal, total > 0 {
                return "Moving \(Int(Double(sent) / Double(total) * 100))%"
            }
            return "Moving…"
        }
        if bot.moving { return "Moving…" }
        return switch bot.modelStatus?.kind {
        case .paused: "Out of usage"
        case .fallback: "Fallback"
        case .returned, nil: nil
        }
    }

    private func toggle(_ id: String) {
        if expanded.remove(id) == nil {
            expanded.insert(id)
            Task { await bots.loadThreads(botID: id) }
        }
    }

    private func loadOpenThreads() async {
        for id in expanded where bots.isLive(id) && bots.threadsByBot[id] == nil {
            await bots.loadThreads(botID: id)
        }
    }
}

/// What keeps the channels' machines from running them, once for each
/// different reason, in the Mac sidebar's words. A machine that is away is
/// named, since it is what is unavailable.
enum BotsStatusCaption {
    @MainActor static func texts(_ bots: BotsStore) -> [String] {
        var texts: [String] = []
        for machine in bots.channelMachines {
            if let text = text(bots, machine: machine), !texts.contains(text) { texts.append(text) }
        }
        return texts
    }

    /// Why one machine's channels do not answer now; nil while they do.
    @MainActor static func text(_ bots: BotsStore, machine: String) -> String? {
        switch bots.state(of: machine) {
        case .ready: nil
        case .starting: "Starting channels…"
        case .off: "Channels are off"
        case .unreachable: "\(bots.displayName(of: machine)) is unavailable"
        case .failed: "Channels could not start"
        }
    }

    /// Why one channel does not answer now; nil while it does.
    @MainActor static func text(_ bots: BotsStore, botID: String) -> String? {
        bots.machineID(of: botID).flatMap { text(bots, machine: $0) }
    }
}

private struct BotsListRow: View {
    let glyph: LucideGlyph
    let title: String
    let trailing: String?
    let running: Bool
    let unread: Bool
    let expanded: Bool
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
                    BotsRowMarks(running: running, unread: unread)
                }
                .padding(.leading, 8)
                .frame(minHeight: 52)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(trailing.map { "\(title), \($0)" } ?? title)
            .accessibilityValue(BotsRowMarks.words(running: running, unread: unread))
            .accessibilityAddTraits(selected ? .isSelected : [])
            Button(action: onToggle) {
                LucideIcon(glyph: .chevronDown, size: 13)
                    .rotationEffect(.degrees(expanded ? 0 : -90))
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(WovenIconButtonStyle())
            .accessibilityLabel(expanded ? "Hide \(title) threads" : "Show \(title) threads")
        }
        .padding(.trailing, 2)
        .background(selected ? theme.palette.themeSoft : .clear,
                    in: RoundedRectangle(cornerRadius: WovenMetrics.controlRadius, style: .continuous))
        .contentShape(.hoverEffect, RoundedRectangle(cornerRadius: WovenMetrics.controlRadius, style: .continuous))
        .hoverEffect(.highlight)
        .foregroundStyle(WovenPalette.foreground)
    }
}

private struct BotsThreadRow: View {
    let title: String
    let isPinned: Bool
    let running: Bool
    let unread: Bool
    let selected: Bool
    let canPin: Bool
    let onOpen: () -> Void
    let onTogglePin: () -> Void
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
                BotsRowMarks(running: running, unread: unread)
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
        .contextMenu {
            Button(isPinned ? "Unpin thread" : "Pin thread", action: onTogglePin).disabled(!canPin)
        }
        .accessibilityLabel(isPinned ? "\(title), pinned" : title)
        .accessibilityValue(BotsRowMarks.words(running: running, unread: unread))
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

/// A row's marks: a turn running, and something the person has not seen.
private struct BotsRowMarks: View {
    let running: Bool
    let unread: Bool
    @Environment(\.wovenTheme) private var theme

    var body: some View {
        if running { ConversationRunningDots() }
        if unread { Circle().fill(theme.palette.themeAccent).frame(width: 8, height: 8) }
    }

    static func words(running: Bool, unread: Bool) -> String {
        [running ? "Running" : nil, unread ? "Unread" : nil].compactMap { $0 }.joined(separator: ", ")
    }
}

private struct BotsListNote: View {
    let text: String

    var body: some View {
        Text(text)
            .font(.footnote)
            .foregroundStyle(WovenPalette.mutedForeground)
            .padding(.leading, 74)
            .frame(minHeight: 32)
    }
}
