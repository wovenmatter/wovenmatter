import SwiftUI

extension EnvironmentValues {
    @Entry var workspaceApplicationModel: ApplicationModel? = nil
    @Entry var openWorkspaceConversation: (String) -> Void = { _ in }
}

struct WorkspaceSessionIndicators: View {
    @Environment(\.workspaceApplicationModel) private var model
    let sessionID: String
    var showsWorking = true
    /// Recents rows leave out a chat's subagents.
    var showsSubagents = true
    /// Recents rows show the linked pull request's number here; project and
    /// Inbox rows show it on their top line.
    var showsPullRequest = false
    var body: some View {
        HStack(spacing: 5) {
            #if os(macOS)
            if showsSubagents { WorkspaceSubagentBadge(sessionID: sessionID, showsWorking: showsWorking) }
            if showsPullRequest { WorkspacePullRequestBadge(sessionID: sessionID) }
            #endif
            if model?.agentTools.timers.contains(where: { $0.sessionID == sessionID && !$0.isPaused }) == true {
                ActiveTimerIcon()
            }
        }
    }
}

/// On the row of a chat with a timer or wake-up set.
struct ActiveTimerIcon: View {
    var body: some View {
        Image(systemName: "timer").font(.system(size: 10)).foregroundStyle(WovenPalette.foreground)
            .help("Active timer").accessibilityLabel("Active timer")
    }
}

extension ApplicationModel {
    /// A timer or wake-up is set in a channel's main chat, or its thread `conversationID`, or with
    /// `includingThreads` in any of its chats. While the channel may not use timers, none fires.
    func hasActiveTimer(channelID: String, conversationID: Int? = nil, includingThreads: Bool = false) -> Bool {
        guard !agentTools.timers.isEmpty, let access = channels.wovenTools, access.allows(channelID),
              access.groups(for: channelID).contains(.timers) else { return false }
        let chats = includingThreads ? channels.savedChats.filter { $0.channelID == channelID }
            : [channels.savedChat(channelID: channelID, conversationID: conversationID)].compactMap { $0 }
        return agentTools.timers.contains { timer in !timer.isPaused && chats.contains { $0.session.id == timer.sessionID } }
    }
}

struct WorkspaceSessionProvenance: View {
    @Environment(\.workspaceApplicationModel) private var model
    let sessionID: String
    var body: some View {
        if let tools = model?.agentTools {
            let timers = tools.timers.filter { $0.sessionID == sessionID && !$0.isPaused }
            if !timers.isEmpty {
                Label(timers.count == 1 ? "Active timer" : "\(timers.count) active timers", systemImage: "timer")
                    .font(.system(size: 12)).foregroundStyle(WovenPalette.foreground)
            }
        }
    }
}

struct WorkspaceIncomingAgentHeader: View {
    @Environment(\.openWorkspaceConversation) private var open
    @Environment(\.workspaceApplicationModel) private var model
    let message: WorkspaceMessageRecord
    var body: some View {
        if let source = message.senderSessionID {
            let kind = message.senderKind
            if kind == .goal {
                HStack(spacing: 5) { LucideIcon(glyph: .compass, size: 12); Text("Goal continuation") }
                    .font(.system(size: 11.5, weight: .medium)).foregroundStyle(WovenPalette.mutedForeground)
            } else if kind == .timer {
                Label("Timer", systemImage: "timer").font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(WovenPalette.mutedForeground)
            } else {
                Button { open(source) } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "arrow.down.left")
                        Text("From \(message.senderSessionTitle ?? "session")")
                            .lineLimit(2).multilineTextAlignment(.trailing)
                        if let harness = message.senderAgent {
                            Text(AgentRuntimeKind(rawValue: harness)?.displayName ?? harness)
                                .foregroundStyle(WovenPalette.mutedForeground)
                        }
                        Image(systemName: "arrow.up.right")
                    }.font(.system(size: 11.5, weight: .medium)).foregroundStyle(WovenPalette.foreground)
                }.buttonStyle(.plain).help("Open the session that sent this message")
            }
        }
    }
}
