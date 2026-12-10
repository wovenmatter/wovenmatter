import SwiftUI
import WovenProtocol

/// Where a chat's subagents stand, over its composer: "2 working · 1 done ·
/// 3 subagents", which opens their tree, three levels deep, each row opening
/// its chat. Absent while the chat has none.
struct ConversationSubagentOverview: View {
    let parentID: String
    @Environment(\.workspaceApplicationModel) private var model
    @Environment(\.openWorkspaceConversation) private var open
    @State private var shown = false

    static let depth = 3

    var body: some View {
        let children = model?.workspace.subagents(of: parentID) ?? []
        if !children.isEmpty {
            Button { shown.toggle() } label: {
                HStack(spacing: ConversationMetrics.labelGap) {
                    LucideIcon(glyph: .gitBranch, size: 12)
                    Text(Self.summary(children))
                        .lineLimit(1)
                    LucideIcon(glyph: .chevronDown, size: 10)
                }
                .font(.system(size: 12))
                .foregroundStyle(WovenPalette.mutedForeground)
                .padding(.horizontal, ConversationMetrics.rowGap)
                .frame(height: ConversationMetrics.actionRowHeight)
                .contentShape(Rectangle())
            }
            .buttonStyle(WovenIconButtonStyle())
            .help("Show this chat's subagents")
            .frame(maxWidth: .infinity, alignment: .leading)
            .popover(isPresented: $shown, arrowEdge: .top) { tree }
        }
    }

    private var tree: some View {
        let children = model?.workspace.subagents(of: parentID) ?? []
        return VStack(alignment: .leading, spacing: 0) {
            if children.isEmpty {
                Text("No subagents yet")
                    .font(.system(size: 12))
                    .foregroundStyle(WovenPalette.mutedForeground)
                    .padding(ConversationMetrics.entryGap)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: ConversationMetrics.hair) {
                        rows(children, level: 0)
                    }
                    .padding(ConversationMetrics.rowGap)
                }
                .frame(maxHeight: 360)
                Divider().opacity(0.35)
                Text(Self.summary(children))
                    .font(.system(size: 11.5))
                    .foregroundStyle(WovenPalette.mutedForeground)
                    .padding(.horizontal, ConversationMetrics.entryGap)
                    .padding(.vertical, ConversationMetrics.rowGap)
            }
        }
        .frame(width: 320, alignment: .leading)
    }

    private func rows(_ chats: [WorkspaceConversationRecord], level: Int) -> AnyView {
        AnyView(ForEach(chats) { chat in
            row(chat, level: level)
            if level + 1 < Self.depth {
                rows(model?.workspace.subagents(of: chat.id) ?? [], level: level + 1)
            }
        })
    }

    private func row(_ chat: WorkspaceConversationRecord, level: Int) -> some View {
        Button {
            shown = false
            open(chat.id)
        } label: {
            HStack(spacing: ConversationMetrics.labelGap) {
                if let kind = chat.runtimeKind {
                    HarnessLogoIcon(logo: HarnessLogo(runtimeKind: kind), size: 13)
                }
                Text(chat.title)
                    .font(.system(size: 12.5))
                    .foregroundStyle(WovenPalette.foreground)
                    .lineLimit(1)
                Spacer(minLength: ConversationMetrics.rowGap)
                Text(Self.status(chat))
                    .font(.system(size: 11.5))
                    .foregroundStyle(chat.activity == .blocked ? WovenPalette.warning : WovenPalette.mutedForeground)
            }
            .padding(.leading, CGFloat(level) * ConversationMetrics.entryGap)
            .padding(.horizontal, ConversationMetrics.labelGap)
            .frame(height: 26)
            .contentShape(Rectangle())
        }
        .buttonStyle(WovenIconButtonStyle())
        .help("Open \(chat.title)")
    }

    static func status(_ chat: WorkspaceConversationRecord) -> String {
        switch chat.activity {
        case .working: "Working"
        case .blocked: chat.awaiting == .approval ? "Needs approval" : "Needs input"
        case .failed: "Failed"
        case .idle: "Done"
        }
    }

    /// "2 working · 1 done · 3 subagents"; a count of none is left out.
    static func summary(_ chats: [WorkspaceConversationRecord]) -> String {
        let working = chats.filter { $0.activity == .working }.count
        let waiting = chats.filter { $0.activity == .blocked }.count
        let done = chats.count - working - waiting
        var parts: [String] = []
        if working > 0 { parts.append("\(working) working") }
        if waiting > 0 { parts.append("\(waiting) waiting") }
        if done > 0 { parts.append("\(done) done") }
        parts.append(chats.count == 1 ? "1 subagent" : "\(chats.count) subagents")
        return parts.joined(separator: " · ")
    }
}

/// How many of a chat's subagents are working, by its row in the sidebar
/// and the Inbox.
struct WorkspaceSubagentBadge: View {
    @Environment(\.workspaceApplicationModel) private var model
    let sessionID: String

    var body: some View {
        let children = model?.workspace.subagents(of: sessionID) ?? []
        let working = children.filter { $0.activity == .working || $0.activity == .blocked }.count
        if working > 0 {
            HStack(spacing: 2) {
                LucideIcon(glyph: .gitBranch, size: 10)
                Text("\(working)").font(.system(size: 10)).monospacedDigit()
            }
            .foregroundStyle(WovenPalette.foreground)
            .help(working == 1 ? "1 subagent working" : "\(working) subagents working")
            .accessibilityElement(children: .combine)
            .accessibilityLabel(working == 1 ? "1 subagent working" : "\(working) subagents working")
        }
    }
}
