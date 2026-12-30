import SwiftUI
import WovenProtocol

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
    /// A timer or wake-up is set there (`activeTimers`).
    func hasActiveTimer(channelID: String, conversationID: Int? = nil, includingThreads: Bool = false,
                        besides shown: [ChannelThread] = []) -> Bool {
        activeTimers(channelID: channelID, conversationID: conversationID, includingThreads: includingThreads, besides: shown) > 0
    }

    /// How many timers and wake-ups are set in a channel's main chat, or its thread `conversationID`, or with
    /// `includingThreads` in any of its chats, besides the threads that show. While the channel may not use timers, none fires.
    func activeTimers(channelID: String, conversationID: Int? = nil, includingThreads: Bool = false,
                      besides shown: [ChannelThread] = []) -> Int {
        guard !agentTools.timers.isEmpty, let access = channels.wovenTools, access.allows(channelID),
              access.groups(for: channelID).contains(.timers) else { return 0 }
        let chats = channels.savedChats.withTimers(channelID: channelID, conversationID: conversationID,
                                                   includingThreads: includingThreads, besides: shown) {
            channels.isDeleted(ChannelTarget(machineID: "", channelID: channelID, conversationID: $0))
        }
        return agentTools.timers.count { timer in !timer.isPaused && chats.contains { $0.session.id == timer.sessionID } }
    }
}

struct WorkspaceSessionProvenance: View {
    @Environment(\.workspaceApplicationModel) private var model
    let sessionID: String
    var body: some View {
        if let tools = model?.agentTools {
            ActiveTimersLabel(count: tools.timers.count { $0.sessionID == sessionID && !$0.isPaused })
        }
    }
}

/// A hover card's line for the timers and wake-ups that are set; nothing for none.
struct ActiveTimersLabel: View {
    let count: Int
    var body: some View {
        if count > 0 {
            Label(count == 1 ? "Active timer" : "\(count) active timers", systemImage: "timer")
                .font(.system(size: 12)).foregroundStyle(WovenPalette.foreground)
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
                WorkspaceTimerLabel()
            } else {
                WorkspaceSenderLink(name: message.senderSessionTitle ?? "session",
                                    harness: message.senderAgent.map { AgentRuntimeKind(rawValue: $0)?.displayName ?? $0 }) { open(source) }
            }
        }
    }
}

/// Above a message a timer or wake-up sent.
struct WorkspaceTimerLabel: View {
    var body: some View {
        Label("Timer", systemImage: "timer").font(.system(size: 11.5, weight: .medium))
            .foregroundStyle(WovenPalette.mutedForeground)
    }
}

/// "From ‹name›" above a message the person did not send. With `open`, it opens who sent it.
struct WorkspaceSenderLink: View {
    let name: String
    var harness: String?
    var help = "Open the session that sent this message"
    let open: (() -> Void)?

    var body: some View {
        if let open {
            Button(action: open) { label.contentShape(Rectangle()) }.buttonStyle(.plain).help(help)
        } else {
            label
        }
    }

    private var label: some View {
        HStack(spacing: 5) {
            Image(systemName: "arrow.down.left")
            Text("From \(name)")
                .lineLimit(2).multilineTextAlignment(.trailing)
            if let harness {
                Text(harness).foregroundStyle(WovenPalette.mutedForeground)
            }
            if open != nil { Image(systemName: "arrow.up.right") }
        }
        .font(.system(size: 11.5, weight: .medium)).foregroundStyle(WovenPalette.foreground)
        #if os(iOS)
        .frame(minHeight: 44)
        #endif
    }
}

/// What a session came to, or that it needs input, on one line that opens it.
struct WorkspaceSessionOutcomeRow: View {
    let title: String
    let outcome: SubagentMark.Outcome?
    var help = "Open this session"
    let open: (() -> Void)?

    var body: some View {
        #if os(iOS)
        Button { open?() } label: { row.frame(minHeight: 44).contentShape(Rectangle()) }
            .buttonStyle(.plain)
            .disabled(open == nil)
        #else
        row
        #endif
    }

    private var row: some View {
        HStack(spacing: ConversationMetrics.labelGap) {
            LucideIcon(glyph: .gitBranch, size: 12)
            (Text(title).fontWeight(.medium) + Text(" " + Self.words(outcome)))
                .lineLimit(1)
            if let open {
                #if os(iOS)
                Text("Open").font(.system(size: 12.5, weight: .medium)).foregroundStyle(WovenPalette.foreground)
                #else
                ConversationTextButton("Open", action: open).help(help)
                #endif
            }
        }
        .font(.system(size: 12))
        .foregroundStyle(WovenPalette.mutedForeground)
    }

    static func words(_ outcome: SubagentMark.Outcome?) -> String {
        switch outcome {
        case .failed: "failed"
        case .stopped: "stopped"
        case .interrupted: "was cut off"
        case .question: "needs input"
        case .unreachable: "could not be reached"
        case .finished, nil: "finished"
        }
    }
}

/// Who sent a channel's message, when not the person: a session's report on
/// one line, or who a message is from, above its words.
struct ChannelSenderHeader: View {
    let sender: ChannelMessageSender
    @Environment(\.workspaceApplicationModel) private var model
    @Environment(\.openWorkspaceConversation) private var openConversation

    var body: some View {
        let session = model?.workspace.conversation(id: sender.sessionID)
        let chat = sender.channelID.flatMap { id in
            model?.channels.openableChat(channelID: id, conversationID: sender.conversationID)
        }
        // Without the chat it came from (deleted, or not in this library yet), the name alone.
        let target = session?.id ?? chat?.session.id
        let open = target.map { id in { openConversation(id) } }
        if let report = sender.report {
            WorkspaceSessionOutcomeRow(title: session?.title ?? sender.name, outcome: report, open: open)
        } else if sender.source == .timer || sender.source == .wakeUp {
            WorkspaceTimerLabel()
        } else {
            WorkspaceSenderLink(name: session?.title ?? sender.name, harness: session?.runtimeName,
                                help: sender.channelID == nil ? "Open the session that sent this message"
                                    : "Open the channel that sent this message", open: open)
        }
    }
}

extension ChannelDisplayEntry {
    /// What Copy takes: a report's one line, else the words.
    var copyText: String {
        sender.flatMap { from in from.report.map { "\(from.name) \(WorkspaceSessionOutcomeRow.words($0))" } } ?? text
    }
}
