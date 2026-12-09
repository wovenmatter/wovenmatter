import SwiftUI

/// A chat drawn as one line under the chat that manages it, in a project's list
/// and the Inbox.
struct ManagedChatLine: Equatable, Identifiable, Sendable {
    let conversation: WorkspaceConversationRecord
    /// Its level under the row it hangs from: 1 directly under it.
    let depth: Int
    /// For each level above its own, from the top, whether the line there goes
    /// on past it to a later chat.
    let continuing: [Bool]
    /// The last chat at its level: its line ends at it.
    let isLast: Bool

    var id: String { conversation.id }

    /// Shown alone under a collapsed row, as the open chat.
    var alone: ManagedChatLine {
        ManagedChatLine(conversation: conversation, depth: 1, continuing: [], isLast: true)
    }
}

/// Which chats manage which, from each chat's manager: the chat that started it.
struct ManagedChatTree: Sendable {
    private let byID: [String: WorkspaceConversationRecord]
    private let children: [String: [WorkspaceConversationRecord]]

    /// `all`: every chat that can be drawn as a line, newest first.
    init(all: [WorkspaceConversationRecord]) {
        byID = Dictionary(all.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var children: [String: [WorkspaceConversationRecord]] = [:]
        for chat in all {
            if let managerID = chat.managerID, managerID != chat.id { children[managerID, default: []].append(chat) }
        }
        self.children = children
    }

    /// The chats of `listed` that are rows of their own: each pinned one, and each
    /// no chat of `listed` manages, directly or through chats between them.
    func roots(of listed: [WorkspaceConversationRecord]) -> [WorkspaceConversationRecord] {
        let listedIDs = Set(listed.map(\.id))
        return listed.filter { chat in
            if chat.isPinned { return true }
            var seen: Set<String> = [chat.id]
            var next = chat.managerID
            while let id = next, seen.insert(id).inserted {
                if listedIDs.contains(id) { return false }
                next = byID[id]?.managerID
            }
            return true
        }
    }

    /// The lines under `rootID`, each followed by its own, newest first at each
    /// level. One is kept when `include` takes it or a line under it; chats in
    /// `excluded`, which are rows of their own, never are.
    func lines(under rootID: String, excluding excluded: Set<String>,
               include: (WorkspaceConversationRecord) -> Bool) -> [ManagedChatLine] {
        guard children[rootID] != nil else { return [] }
        // Each chat once, however the managers run.
        var seen = excluded.union([rootID])
        var tree: [String: [WorkspaceConversationRecord]] = [:]
        var queue = [rootID]
        while !queue.isEmpty {
            let id = queue.removeFirst()
            let next = (children[id] ?? []).filter { seen.insert($0.id).inserted }
            tree[id] = next
            queue += next.map(\.id)
        }
        var kept: [String: [WorkspaceConversationRecord]] = [:]
        func keptChildren(_ id: String) -> [WorkspaceConversationRecord] {
            if let known = kept[id] { return known }
            let value = (tree[id] ?? []).filter { include($0) || !keptChildren($0.id).isEmpty }
            kept[id] = value
            return value
        }
        var lines: [ManagedChatLine] = []
        func add(under id: String, depth: Int, continuing: [Bool]) {
            let shown = keptChildren(id)
            for (index, chat) in shown.enumerated() {
                let last = index == shown.count - 1
                lines.append(ManagedChatLine(conversation: chat, depth: depth, continuing: continuing, isLast: last))
                add(under: chat.id, depth: depth + 1, continuing: continuing + [!last])
            }
        }
        add(under: rootID, depth: 1, continuing: [])
        return lines
    }
}

/// Where the lines joining managed chats run, across a list's rows.
enum ManagedChatGuide {
    /// The middle of a chat row's agent icon, where its line starts.
    static let rootAnchor: CGFloat = 18.5
    /// The middle of a line row's icon, from the row's own edge.
    static let lineAnchor: CGFloat = 19.5
    /// How far the elbow reaches past the line to the row it joins.
    static let elbow: CGFloat = 6
    static let color = WovenPalette.foreground.opacity(0.28)

    /// The line a row at `depth` hangs from: its manager's icon.
    static func anchor(_ depth: Int) -> CGFloat {
        depth == 0 ? rootAnchor : inset(depth) + lineAnchor
    }

    /// Where a row at `depth` starts.
    static func inset(_ depth: Int) -> CGFloat {
        anchor(depth - 1) + elbow
    }
}

/// The lines beside a managed chat's row: those passing it to later chats, and its
/// own, which ends at it when it is the last.
private struct ManagedChatGuides: View {
    let line: ManagedChatLine

    var body: some View {
        Canvas { context, size in
            let mid = size.height / 2
            var path = Path()
            for (index, goesOn) in line.continuing.enumerated() where goesOn {
                let x = ManagedChatGuide.anchor(index)
                path.move(to: CGPoint(x: x, y: 0))
                path.addLine(to: CGPoint(x: x, y: size.height))
            }
            let x = ManagedChatGuide.anchor(line.depth - 1)
            let end = ManagedChatGuide.inset(line.depth)
            let radius: CGFloat = 4
            if line.isLast {
                path.move(to: CGPoint(x: x, y: 0))
                path.addLine(to: CGPoint(x: x, y: mid - radius))
                path.addQuadCurve(to: CGPoint(x: x + radius, y: mid), control: CGPoint(x: x, y: mid))
            } else {
                path.move(to: CGPoint(x: x, y: 0))
                path.addLine(to: CGPoint(x: x, y: size.height))
                path.move(to: CGPoint(x: x, y: mid))
            }
            path.addLine(to: CGPoint(x: end, y: mid))
            context.stroke(path, with: .color(ManagedChatGuide.color), lineWidth: 1)
        }
        .frame(width: ManagedChatGuide.inset(line.depth), height: WovenMetrics.rowHeight)
        .accessibilityHidden(true)
    }
}

/// A chat another chat manages, as one line under it: the row Recents uses, with
/// the chat's agent icon.
struct ManagedChatLineRow: View {
    let line: ManagedChatLine
    let selection: SidebarSelection
    let isRunning: Bool
    /// Settle or Un-settle, in the Inbox.
    var inboxAction: InboxRowAction? = nil
    let onConversationAction: (WorkspaceConversationRecord, ConversationMenuAction) -> Void
    let onPress: (Bool) -> Void
    let action: () -> Void

    var body: some View {
        let chat = line.conversation
        HStack(spacing: 0) {
            ManagedChatGuides(line: line)
            SidebarSelectedRow(selection: selection, conversationID: chat.id) { selected in
                RailRow(
                    icon: .messageSquare,
                    harnessLogo: chat.runtimeKind.map { HarnessLogo(runtimeKind: $0) },
                    title: listPreview(chat.title, limit: 160),
                    hoverID: "managed-conversation:\(chat.id)",
                    showsPin: chat.isPinned,
                    selected: selected,
                    isRunningConversation: isRunning,
                    conversationID: chat.id,
                    isUnread: chat.unread,
                    onPress: onPress,
                    action: action
                )
                .modifier(ConversationContextMenu(
                    conversation: chat,
                    isRunning: isRunning,
                    inboxAction: inboxAction,
                    onAction: onConversationAction
                ))
            }
        }
    }
}

/// A managing chat's chevron, which shows or hides the chats under it. While they
/// are hidden its row also shows their work and unread replies.
struct ManagedChatsDisclosure {
    let expanded: Bool
    /// A chat under it is working, or has a reply the person has not seen.
    let running: Bool
    let unread: Bool
    let toggle: () -> Void

    init(expanded: Bool, lines: [ManagedChatLine], isRunning: (WorkspaceConversationRecord) -> Bool,
         toggle: @escaping () -> Void) {
        self.expanded = expanded
        running = lines.contains { isRunning($0.conversation) }
        unread = lines.contains { $0.conversation.unread }
        self.toggle = toggle
    }

    /// The key it is kept collapsed by in the sidebar's store of collapsed sections.
    static func key(_ conversationID: String) -> String { "managed-chats:\(conversationID)" }
}

/// The chevron on a managing chat's row, level with its agent line, and the start
/// of the line down to the chats under it while they show.
struct ManagedChatsDisclosureOverlay: View {
    let disclosure: ManagedChatsDisclosure
    let title: String

    var body: some View {
        ZStack(alignment: .bottomLeading) {
            if disclosure.expanded {
                Rectangle()
                    .fill(ManagedChatGuide.color)
                    .frame(width: 1, height: 9)
                    .offset(x: ManagedChatGuide.rootAnchor - 0.5)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
            HStack {
                Spacer()
                Button(action: disclosure.toggle) {
                    LucideIcon(glyph: .chevronDown, size: 12)
                        .rotationEffect(.degrees(disclosure.expanded ? 0 : -90))
                        .frame(width: 24, height: 22)
                }
                .buttonStyle(WovenIconButtonStyle())
                .help(disclosure.expanded ? "Hide chats" : "Show chats")
                .accessibilityLabel(disclosure.expanded ? "Hide chats \(title) manages" : "Show chats \(title) manages")
                .padding(.trailing, 6)
                .padding(.bottom, 5)
            }
        }
    }
}
