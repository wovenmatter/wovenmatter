import SwiftUI
import WovenProtocol

/// Where a chat's subagents stand, over its composer: "2 working · 1 done ·
/// 3 subagents", which opens their whole tree, each row what its card shows,
/// opening its chat. A channel chat's says "sessions". Absent while the chat has none.
struct ConversationSubagentOverview: View {
    enum Parent {
        case chat(String)
        case channelChat(ChannelChatKey)
    }

    let parent: Parent
    @Environment(\.workspaceApplicationModel) private var model
    @Environment(\.openWorkspaceConversation) private var open
    @Environment(\.startedSessionNoun) private var noun
    @State private var shown = false

    private var children: [WorkspaceConversationRecord] {
        switch parent {
        case .chat(let id): model?.workspace.subagents(of: id) ?? []
        case .channelChat(let chat): model?.workspace.channelSessions[chat] ?? []
        }
    }

    var body: some View {
        let children = children
        if !children.isEmpty {
            Button { shown.toggle() } label: {
                HStack(spacing: ConversationMetrics.labelGap) {
                    LucideIcon(glyph: .gitBranch, size: 12)
                    Text(summary(children))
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
            .help("Show this chat's \(noun)s")
            .frame(maxWidth: .infinity, alignment: .leading)
            .popover(isPresented: $shown, arrowEdge: .top) { tree }
        }
    }

    private var tree: some View {
        let children = children
        return VStack(alignment: .leading, spacing: 0) {
            if children.isEmpty {
                Text("No \(noun)s yet")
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
                Text(summary(children))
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
            rows(model?.workspace.subagents(of: chat.id) ?? [], level: level + 1)
        })
    }

    private func row(_ chat: WorkspaceConversationRecord, level: Int) -> some View {
        let summary = SubagentSummary(chat.id, in: model)
        return Button {
            shown = false
            open(chat.id)
        } label: {
            HStack(alignment: .top, spacing: ConversationMetrics.labelGap) {
                SubagentLogo(runtime: summary.runtime, status: summary.status, size: 11)
                    .frame(width: 20, height: 20)
                VStack(alignment: .leading, spacing: 0) {
                    HStack(alignment: .firstTextBaseline, spacing: ConversationMetrics.labelGap) {
                        Text(summary.title)
                            .font(.system(size: 12.5))
                            .foregroundStyle(WovenPalette.foreground)
                            .lineLimit(1)
                        Spacer(minLength: ConversationMetrics.rowGap)
                        SubagentStatusLabel(status: summary.status)
                        SubagentElapsed(worked: summary.worked, since: summary.since)
                    }
                    if let line = [summary.configuration, summary.preview?.nonempty].compactMap({ $0 }).joined(separator: " · ").nonempty {
                        Text(line)
                            .font(.system(size: 11.5))
                            .foregroundStyle(WovenPalette.mutedForeground)
                            .lineLimit(1)
                    }
                }
            }
            .padding(.leading, CGFloat(level) * ConversationMetrics.entryGap)
            .padding(.horizontal, ConversationMetrics.labelGap)
            .padding(.vertical, ConversationMetrics.tight)
            .contentShape(Rectangle())
        }
        .buttonStyle(WovenIconButtonStyle())
        .help("Open \(chat.title)")
    }

    /// "2 working · 1 waiting · 1 failed · 1 done · 5 subagents", by each
    /// one's `SubagentStatus`; a count of none is left out, and a stopped one
    /// counts as done.
    private func summary(_ chats: [WorkspaceConversationRecord]) -> String {
        let statuses = chats.map { SubagentSummary($0.id, in: model).status }
        let working = statuses.filter { $0 == .working }.count
        let waiting = statuses.filter { $0?.waits == true }.count
        let failed = statuses.filter { $0 == .failed }.count
        let done = statuses.filter { $0 == .done || $0 == .stopped }.count
        var parts: [String] = []
        if working > 0 { parts.append("\(working) working") }
        if waiting > 0 { parts.append("\(waiting) waiting") }
        if failed > 0 { parts.append("\(failed) failed") }
        if done > 0 { parts.append("\(done) done") }
        parts.append(chats.count == 1 ? "1 \(noun)" : "\(chats.count) \(noun)s")
        return parts.joined(separator: " · ")
    }
}

/// By a chat's row in the sidebar and the Inbox: "Needs approval" or "Needs
/// input" in warning's ink while a subagent of it, however deep, waits
/// (approval first, as only the person gives it), else how many of them are working.
struct WorkspaceSubagentBadge: View {
    @Environment(\.workspaceApplicationModel) private var model
    let sessionID: String
    var showsWorking = true

    var body: some View {
        let children = model?.workspace.subagentsBelow(sessionID) ?? []
        let waiting = children.filter { $0.activity == .blocked }
        let working = children.filter { $0.activity == .working }.count
        if !waiting.isEmpty {
            let approval = waiting.contains { $0.awaiting == .approval }
            WaitingLabel(text: approval ? "Needs approval" : "Needs input")
                .help(approval ? "A subagent waits for your approval" : "A subagent waits for an answer")
        } else if showsWorking && working > 0 {
            SubagentCount(count: working)
        }
    }
}

/// On a row whose chat waits on the person.
struct WaitingLabel: View {
    var text = "Needs approval"

    var body: some View {
        Text(text)
            .font(.system(size: 10, weight: .medium))
            .foregroundStyle(WovenPalette.warning)
            .lineLimit(1)
    }
}

struct SubagentCount: View {
    let count: Int

    var body: some View {
        HStack(spacing: 3) {
            LucideIcon(glyph: .bot, size: 14)
            Text("\(count)").font(.system(size: 11.5, weight: .medium)).monospacedDigit()
        }
        .foregroundStyle(count > 0 ? WovenPalette.success : WovenPalette.mutedForeground)
        .fixedSize()
        .accessibilityElement(children: .combine)
        .accessibilityLabel(count == 1 ? "1 subagent running" : "\(count) subagents running")
    }
}
