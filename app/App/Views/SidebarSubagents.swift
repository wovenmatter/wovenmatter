import SwiftUI

/// Preorder keeps each family together in the lazy list. Each flag says whether
/// that ancestor's branch continues to a later sibling. A root has no guide.
struct ProjectChatRow: Identifiable, Equatable, Sendable {
    let presentation: ConversationRowPresentation
    let guide: [Bool]
    let expanded: Bool?
    /// What the person's Show or Hide stores: it holds only while the family
    /// stays as it was, working or done since the same message.
    let disclosureKey: String
    var id: String { presentation.id }
    var root: Bool { guide.isEmpty }

    private static let prefix = "subagents:"

    /// The caller supplies only this page's chats. A pin or a missing parent
    /// (including a channel chat) gives a chat its own full row. A family is open
    /// while it works and folds once it is done, unless the person changed it
    /// since; `stale` is what they changed before it last started or finished.
    static func rows(_ chats: [ConversationRowPresentation], matches: Set<String>?,
                     changed: Set<String>) -> (pinned: [Self], recent: [Self], stale: Set<String>) {
        let ids = Set(chats.map(\.id))
        var parents: [String: String] = [:]
        var below: [String: [String]] = [:]
        for chat in chats where !chat.conversation.isPinned {
            if let parent = chat.conversation.parentID, ids.contains(parent) {
                parents[chat.id] = parent
                below[parent, default: []].append(chat.id)
            }
        }
        let records = Dictionary(chats.map { ($0.id, $0.conversation) }, uniquingKeysWith: { first, _ in first })
        var keys: [String: String] = [:]
        func disclosureKey(_ id: String) -> String {
            if let key = keys[id] { return key }
            var working = false
            var latest: Date?
            var seen: Set<String> = []
            var next = [id]
            while let member = next.popLast() {
                guard seen.insert(member).inserted, let chat = records[member] else { continue }
                switch chat.activity {
                case .working, .blocked: working = true
                case .idle, .failed: if chat.subagent?.working == true { working = true }
                }
                if let at = chat.lastMessageAt, latest.map({ at > $0 }) ?? true { latest = at }
                next += below[member] ?? []
            }
            let token = working ? "working" : latest.map { "\(Int64($0.timeIntervalSince1970 * 1000))" } ?? "done"
            let key = "\(prefix)\(id)@\(token)"
            keys[id] = key
            return key
        }
        // A match reveals its path without changing the saved disclosure.
        var shown = matches ?? ids
        if let matches {
            for id in matches {
                var next = parents[id]
                while let parent = next, shown.insert(parent).inserted { next = parents[parent] }
            }
        }
        var children: [String: [ConversationRowPresentation]] = [:]
        var pins: [ConversationRowPresentation] = []
        var rest: [ConversationRowPresentation] = []
        for chat in chats where shown.contains(chat.id) {
            if let parent = parents[chat.id] {
                children[parent, default: []].append(chat)
            } else if chat.conversation.isPinned {
                pins.append(chat)
            } else {
                rest.append(chat)
            }
        }
        pins.sort { PinnedOrder.precedes(($0.conversation.pinOrder, $0.id), ($1.conversation.pinOrder, $1.id)) }

        func flatten(_ roots: [ConversationRowPresentation]) -> [Self] {
            var result: [Self] = []
            var stack = roots.reversed().map { ($0, [Bool]()) }
            while let (chat, guide) = stack.popLast() {
                let lines = children[chat.id] ?? []
                let key = disclosureKey(chat.id)
                let expanded = matches != nil || (key.hasSuffix("@working") != changed.contains(key))
                result.append(Self(presentation: chat, guide: guide,
                                   expanded: lines.isEmpty || matches != nil ? nil : expanded,
                                   disclosureKey: key))
                guard expanded else { continue }
                for index in lines.indices.reversed() {
                    // Cap visual indentation so deeply nested titles stay readable.
                    let branch = guide.prefix(4) + [index < lines.count - 1]
                    stack.append((lines[index], Array(branch)))
                }
            }
            return result
        }
        let pinned = flatten(pins)
        let recent = flatten(rest)
        // Only this page's chats, so another project's choices wait for its page.
        var stale: Set<String> = []
        for key in changed where key.hasPrefix(prefix) {
            let rest = key.dropFirst(prefix.count)
            let id = String(rest[..<(rest.lastIndex(of: "@") ?? rest.endIndex)])
            if ids.contains(id), below[id] == nil || disclosureKey(id) != key { stale.insert(key) }
        }
        return (pinned, recent, stale)
    }
}

/// The elbow below the parent's device icon and the verticals to later siblings.
private struct SubagentGuide: View {
    let branches: [Bool]

    var body: some View {
        Canvas { context, size in
            var path = Path()
            for (level, continues) in branches.enumerated() {
                let x = 18 + CGFloat(level) * 18
                if continues {
                    path.move(to: CGPoint(x: x, y: 0))
                    path.addLine(to: CGPoint(x: x, y: size.height))
                }
                if level == branches.count - 1 {
                    let y = size.height / 2
                    path.move(to: CGPoint(x: x, y: continues ? y : 0))
                    if !continues {
                        path.addLine(to: CGPoint(x: x, y: y - 5))
                        path.addQuadCurve(to: CGPoint(x: x + 5, y: y), control: CGPoint(x: x, y: y))
                    }
                    path.addLine(to: CGPoint(x: x + 11, y: y))
                }
            }
            context.stroke(path, with: .color(WovenPalette.foreground.opacity(0.28)), lineWidth: 1)
        }
        .frame(width: 11 + CGFloat(branches.count) * 18)
        .accessibilityHidden(true)
    }
}

struct SubagentDisclosure {
    let expanded: Bool
    let toggle: () -> Void
}

/// A chat's working subagents and the chevron that folds them. Its row keeps
/// a hidden copy just left of the harness logo or status and lays the button
/// over it, so that column stays at the far right on every row.
struct SubagentFold: View {
    let count: Int
    let expanded: Bool

    /// The width of the harness logo or status at the end of a row.
    static let endWidth: CGFloat = 14
    /// The row's inside margin, that end and the space before it, less the
    /// button's own padding: the chevron sits as close to the end as the
    /// Inbox's count does.
    static let trailingInset: CGFloat = 12 + endWidth + 5 - padding
    private static let padding: CGFloat = 5

    /// What the row keeps for the button: its width less its trailing padding,
    /// and no height, so the line keeps its own.
    var placeholder: some View {
        hidden().padding(.trailing, -Self.padding).frame(height: 0)
    }

    var body: some View {
        HStack(spacing: 4) {
            SubagentCount(count: count)
            LucideIcon(glyph: .chevronDown, size: 12)
                .rotationEffect(.degrees(expanded ? 0 : -90))
        }
        .padding(.horizontal, Self.padding)
        .frame(height: 22)
    }
}

struct SubagentRowLabel: View {
    let guide: [Bool]
    let title: String
    let logo: HarnessLogo?
    let status: SubagentStatus?
    let unread: Bool
    let selected: Bool
    let hovered: Bool
    let activity: ConversationActivityPresentation
    let fold: SubagentFold?

    var body: some View {
        HStack(spacing: 6) {
            SubagentGuide(branches: guide)
            if let logo {
                HarnessLogoIcon(logo: logo, size: 13)
            } else {
                LucideIcon(glyph: .terminal, size: 13)
            }
            Text(title)
                .font(.system(size: 12.5, weight: selected ? .medium : .regular))
                .lineLimit(1)
                .frame(maxWidth: .infinity, alignment: .leading)
            if unread { UnreadDot() }
            // The fold keeps the same space before the status as before a harness logo.
            HStack(spacing: 5) {
                if let fold { fold.placeholder }
                if let status {
                    Group {
                        switch status {
                        case .working: Circle().fill(WovenPalette.success).frame(width: 6, height: 6)
                        case .done: LucideIcon(glyph: .check, size: 12)
                        case .stopped: LucideIcon(glyph: .close, size: 12)
                        case .failed: LucideIcon(glyph: .alertTriangle, size: 12)
                        case .approval, .input: LucideIcon(glyph: .alertCircle, size: 12)
                        }
                    }
                    .foregroundStyle(status == .done ? WovenPalette.mutedForeground : status.ring)
                    .frame(width: SubagentFold.endWidth)
                } else if fold != nil {
                    Color.clear.frame(width: SubagentFold.endWidth, height: 1)
                }
            }
        }
        .foregroundStyle(WovenPalette.foreground)
        .padding(.trailing, 12)
        .frame(height: WovenMetrics.rowHeight)
        .background {
            ActiveConversationRowBackground(presentation: activity, selected: selected,
                                            hovered: hovered, cornerRadius: WovenMetrics.controlRadius)
        }
        .contentShape(Rectangle())
    }
}
