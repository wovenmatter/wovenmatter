import SwiftUI
import WovenProtocol

extension EnvironmentValues {
    @Entry var workspaceApplicationModel: ApplicationModel? = nil
    @Entry var openWorkspaceConversation: (String) -> Void = { _ in }
}

struct WorkspaceSessionIndicators: View {
    @Environment(\.workspaceApplicationModel) private var model
    let sessionID: String
    /// What the chat waits on other than the person, said in words.
    var waiting: SessionWaiting? = nil
    var body: some View {
        HStack(spacing: 5) {
            if let waiting {
                Text(SessionLiveStatus.waitingText(waiting))
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(WovenPalette.foreground)
                    .lineLimit(1)
                    .fixedSize()
            }
            // The words count the subagents it waits on.
            WorkspaceSubagentBadge(sessionID: sessionID, showsWorking: waiting?.kind != .subagents)
            if waiting?.kind != .timer, waiting?.kind != .wakeUp,
               model?.agentTools.timers.contains(where: { $0.sessionID == sessionID && !$0.isPaused }) == true {
                Image(systemName: "timer").font(.system(size: 10)).foregroundStyle(WovenPalette.foreground)
                    .help("Active timer").accessibilityLabel("Active timer")
            }
        }
    }
}

/// How long ago a running turn last showed output, counting each second,
/// with "No output" before it once that is `SessionLiveStatus.quietAfter`
/// or longer, unless the turn waits on something (`showsQuiet`).
struct LiveOutputTime: View {
    let output: LiveOutput
    var showsQuiet = true

    var body: some View {
        if let at = output.at {
            TimelineView(.periodic(from: at, by: 1)) { context in
                let since = SessionLiveStatus.since(context.date.timeIntervalSince(at))
                if showsQuiet, SessionLiveStatus.isQuiet(lastOutput: at, now: context.date) {
                    Text("No output \(since)")
                        .accessibilityLabel("No output for \(since)")
                } else {
                    Text(since)
                        .accessibilityLabel(since == "now" ? "Output now" : "Last output \(since) ago")
                }
            }
            .lineLimit(1)
            .fixedSize()
        }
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
