import SwiftUI

/// Preorder keeps each family together in the lazy list. Each flag says whether
/// that ancestor's branch continues to a later sibling. A root has no guide.
struct ProjectChatRow: Identifiable, Equatable, Sendable {
    let presentation: ConversationRowPresentation
    let guide: [Bool]
    let expanded: Bool?
    var id: String { presentation.id }
    var root: Bool { guide.isEmpty }

    static func key(_ id: String) -> String { "subagents:\(id)" }

    /// The caller supplies only this page's chats. A pin or a missing parent
    /// (including a bot chat) gives a chat its own full row.
    static func rows(_ chats: [ConversationRowPresentation], matches: Set<String>?,
                     collapsed: Set<String>) -> (pinned: [Self], recent: [Self]) {
        let ids = Set(chats.map(\.id))
        var parents: [String: String] = [:]
        for chat in chats where !chat.conversation.isPinned {
            if let parent = chat.conversation.parentID, ids.contains(parent) {
                parents[chat.id] = parent
            }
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
                let expanded = matches != nil || !collapsed.contains(key(chat.id))
                result.append(Self(presentation: chat, guide: guide,
                                   expanded: lines.isEmpty || matches != nil ? nil : expanded))
                guard expanded else { continue }
                for index in lines.indices.reversed() {
                    // Cap visual indentation so deeply nested titles stay readable.
                    let branch = guide.prefix(4) + [index < lines.count - 1]
                    stack.append((lines[index], Array(branch)))
                }
            }
            return result
        }
        return (flatten(pins), flatten(rest))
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

struct SubagentRowLabel: View {
    let guide: [Bool]
    let title: String
    let logo: HarnessLogo?
    let status: SubagentStatus?
    let unread: Bool
    let selected: Bool
    let hovered: Bool
    let activity: ConversationActivityPresentation
    let hasDisclosure: Bool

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
            }
        }
        .foregroundStyle(WovenPalette.foreground)
        .padding(.trailing, hasDisclosure ? 67 : 12)
        .frame(height: WovenMetrics.rowHeight)
        .background {
            ActiveConversationRowBackground(presentation: activity, selected: selected,
                                            hovered: hovered, cornerRadius: WovenMetrics.controlRadius)
        }
        .contentShape(Rectangle())
    }
}
