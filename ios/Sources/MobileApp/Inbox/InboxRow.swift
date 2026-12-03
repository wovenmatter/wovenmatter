import SwiftUI
import WovenProtocol

/// Whether an Inbox row's thread has a turn going.
enum InboxRowActivity: Equatable {
    case idle
    case running
    /// The turn waits on the person: a question, an approval, a form.
    case waiting
}

/// One Inbox row: its agent's logo or the bot's glyph, the title (stronger
/// while unread) with a short time at the trailing edge, and under it where
/// the thread lives with its marks: pinned, running or waiting, and unread.
struct InboxRow<Icon: View>: View {
    let title: String
    let place: String
    let date: Date
    let unread: Bool
    let isPinned: Bool
    let activity: InboxRowActivity
    /// A settled row, quieter than the rest.
    var settled = false
    let identifier: String
    @ViewBuilder var icon: () -> Icon
    let action: () -> Void
    @Environment(\.wovenTheme) private var theme
    @ScaledMetric(relativeTo: .body) private var iconColumn: CGFloat = 26

    var body: some View {
        Button(action: action) {
            HStack(alignment: .top, spacing: 12) {
                icon()
                    .frame(width: iconColumn, height: iconColumn)
                VStack(alignment: .leading, spacing: 3) {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text(title)
                            .font(.body.weight(unread ? .semibold : .regular))
                            .lineLimit(1)
                        Spacer(minLength: 4)
                        InboxTime(date: date)
                    }
                    HStack(spacing: 6) {
                        Text(place)
                            .font(.footnote)
                            .foregroundStyle(WovenPalette.mutedForeground)
                            .lineLimit(1)
                        Spacer(minLength: 4)
                        marks
                    }
                }
                // The hairline between rows starts under the title, as the reference list has it.
                .alignmentGuide(.listRowSeparatorLeading) { $0[.leading] }
            }
            .foregroundStyle(WovenPalette.foreground)
            .opacity(settled ? 0.7 : 1)
            .padding(.horizontal, 6)
            .padding(.vertical, 10)
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(FolderRowButtonStyle())
        .accessibilityLabel(title)
        .accessibilityValue(accessibilityValue)
        .accessibilityIdentifier(identifier)
    }

    @ViewBuilder private var marks: some View {
        if isPinned {
            LucideIcon(glyph: .pin, size: 12).foregroundStyle(WovenPalette.mutedForeground)
        }
        switch activity {
        case .running: ConversationRunningDots()
        case .waiting: LucideIcon(glyph: .alertCircle, size: 13).foregroundStyle(theme.palette.themeAccent)
        case .idle: EmptyView()
        }
        if unread {
            Circle().fill(theme.palette.themeAccent).frame(width: 8, height: 8)
        }
    }

    private var accessibilityValue: String {
        var parts: [String] = []
        if unread { parts.append("Unread") }
        if activity == .running { parts.append("Running") }
        if activity == .waiting { parts.append("Waiting for you") }
        if isPinned { parts.append("Pinned") }
        if settled { parts.append("Settled") }
        parts.append(place)
        if date > .distantPast { parts.append(date.formatted(.relative(presentation: .named))) }
        return parts.joined(separator: ", ")
    }
}

/// A row's time, short as the reference list has it ("<1m", "27m", "3h", "2d",
/// then the day), kept current while the list shows.
struct InboxTime: View {
    let date: Date

    var body: some View {
        TimelineView(.periodic(from: .now, by: 30)) { context in
            Text(Self.short(date, now: context.date))
                .font(.caption)
                .monospacedDigit()
                .foregroundStyle(WovenPalette.mutedForeground)
                .lineLimit(1)
        }
        .fixedSize()
    }

    static func short(_ date: Date, now: Date) -> String {
        guard date > .distantPast else { return "" }
        let seconds = max(0, now.timeIntervalSince(date))
        switch seconds {
        case ..<60: return "<1m"
        case ..<3600: return "\(Int(seconds / 60))m"
        case ..<86_400: return "\(Int(seconds / 3600))h"
        case ..<(7 * 86_400): return "\(Int(seconds / 86_400))d"
        default:
            let sameYear = Calendar.current.isDate(date, equalTo: now, toGranularity: .year)
            return sameYear
                ? date.formatted(.dateTime.month(.abbreviated).day())
                : date.formatted(.dateTime.month(.abbreviated).day().year())
        }
    }
}

/// How a bot chat names itself and where it lives, as the Mac's Inbox rows say it.
struct InboxBotChatLabel {
    let title: String
    let place: String
    let glyph: LucideGlyph

    init(_ chat: BotChatSummary) {
        let (place, glyph, untitled): (String, LucideGlyph, String) = switch chat.kind {
        case .main: ("Main channel", .bot, "Bot")
        case .thread: (chat.botName ?? "Bot", .messageSquare, "Untitled thread")
        case .forum: ("Bots", .messageSquareReply, "Forum")
        case .forumThread: ("Forum", .messageSquare, "Untitled thread")
        }
        self.place = place
        self.glyph = glyph
        title = chat.title.isEmpty ? untitled : chat.title
    }
}

/// A section's line: its name and count, a hairline to the edge, and a
/// chevron that folds it. The Settled shelf starts folded.
struct InboxSectionHeading: View {
    let title: String
    var count: Int? = nil
    let expanded: Bool
    let identifier: String
    let toggle: () -> Void
    @Environment(\.wovenTheme) private var theme

    var body: some View {
        Button(action: toggle) {
            HStack(spacing: 10) {
                Text(count.map { "\(title) (\($0))" } ?? title)
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(WovenPalette.mutedForeground)
                    .lineLimit(1)
                    .fixedSize()
                Rectangle()
                    .fill(theme.palette.border)
                    .frame(height: 1)
                    .frame(maxWidth: .infinity)
                LucideIcon(glyph: .chevronDown, size: 12)
                    .rotationEffect(.degrees(expanded ? 0 : -90))
                    .foregroundStyle(WovenPalette.mutedForeground)
            }
            .padding(.horizontal, 6)
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(count.map { "\(title), \($0)" } ?? title)
        .accessibilityValue(expanded ? "Expanded" : "Collapsed")
        .accessibilityAddTraits(.isHeader)
        .accessibilityIdentifier(identifier)
    }
}

/// A calm line where rows would be: what is (not) here, and what brings rows back.
struct InboxEmptyState: View {
    let title: String
    let caption: String
    var glyph: LucideGlyph? = nil
    let identifier: String

    var body: some View {
        VStack(spacing: 6) {
            if let glyph {
                LucideIcon(glyph: glyph, size: 22)
                    .foregroundStyle(WovenPalette.mutedForeground)
                    .padding(.bottom, 4)
            }
            Text(title)
                .font(.callout.weight(.medium))
                .foregroundStyle(WovenPalette.foreground)
            Text(caption)
                .font(.footnote)
                .foregroundStyle(WovenPalette.mutedForeground)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity)
        .padding(.horizontal, 24)
        .padding(.vertical, 32)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier(identifier)
    }
}
