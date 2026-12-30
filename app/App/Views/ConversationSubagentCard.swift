import SwiftUI
import WovenProtocol

/// Where a subagent stands, as its card and the overview show it: its
/// owner's run state while a turn runs, else as its synced transcript shows
/// (`Session.subagent`), as `read_session` tells its parent: working while
/// it is not done (its own subagents work for it, or it goes on where it
/// moved), else how its newest turn ended.
enum SubagentStatus: Equatable {
    case working, approval, input, done, failed, stopped

    /// Nil while it is idle on a machine out of reach, or has ended no turn.
    init?(_ chat: WorkspaceConversationRecord, reachable: Bool) {
        switch chat.activity {
        case .working: self = .working
        case .blocked: self = chat.awaiting == .approval ? .approval : .input
        case .failed: self = .failed
        case .idle:
            guard reachable else { return nil }
            if chat.subagent?.working == true {
                self = .working
                return
            }
            switch chat.subagent?.outcome {
            case .finished?: self = .done
            case .failed?: self = .failed
            case .stopped?, .interrupted?: self = .stopped
            default: return nil
            }
        }
    }

    var label: String {
        switch self {
        case .working: "Working"
        case .approval: "Needs approval"
        case .input: "Needs input"
        case .done: "Done"
        case .failed: "Failed"
        case .stopped: "Stopped"
        }
    }

    /// It waits on the person, or its parent.
    var waits: Bool { self == .approval || self == .input }
    /// A turn of it runs.
    var runs: Bool { self == .working || waits }

    var ring: Color {
        switch self {
        case .working: WovenPalette.primary
        case .approval, .input: WovenPalette.warning
        case .done: WovenPalette.success
        case .failed: WovenPalette.danger
        case .stopped: WovenPalette.mutedForeground.opacity(0.5)
        }
    }
}

extension EnvironmentValues {
    /// What a chat calls the sessions it started: a channel's are managed independently, not subagents.
    @Entry var startedSessionNoun = "subagent"
}

/// A subagent as its card and the overview show it: its own synced row and
/// its owner's run state, its choices named as the composer names them, else
/// as its card's notice named them when it started.
@MainActor
struct SubagentSummary {
    let id: String
    let title: String
    let runtime: RuntimeKind?
    /// "Opus 4.5 High · Full access".
    let configuration: String?
    let status: SubagentStatus?
    /// How long its finished turns ran.
    let worked: TimeInterval
    /// When the turn under way started, while one runs.
    let since: Date?
    let preview: String?

    init(_ id: String, started: SubagentMark? = nil, in model: ApplicationModel?, noun: String = "subagent") {
        let chat = model?.workspace.conversation(id: id)
        let reachable = chat.flatMap { try? model?.workspace.server(for: $0.machineID) } != nil
        self.id = id
        title = chat?.title ?? noun.capitalized
        runtime = chat?.runtime ?? started?.started?.runtime
        status = chat.flatMap { SubagentStatus($0, reachable: reachable) }
        worked = chat?.subagent?.worked ?? 0
        since = status?.runs == true ? chat?.subagent?.since : nil
        preview = chat?.lastMessagePreview
        configuration = Self.configuration(runtime: runtime, model: chat?.model ?? started?.started?.model,
                                           thinking: chat?.thinking ?? started?.started?.thinking,
                                           permission: chat?.permission ?? started?.permission,
                                           started: started, settings: model?.settings)
    }

    /// Its model and thinking level as `HarnessModelLabel` names them, and its
    /// permission mode, each by the names its runtime last reported.
    private static func configuration(runtime: RuntimeKind?, model: String?, thinking: String?, permission: String?,
                                      started: SubagentMark?, settings: SettingsStore?) -> String? {
        guard let runtime else { return model?.nonempty }
        let known = settings?.sessionSettings(runtime: runtime,
                                              choices: RuntimeChoices(model: model, thinking: thinking, permission: permission))
        func name(_ id: String?, _ names: [String: SessionOptionMetadata]?, startedID: String?, startedName: String?) -> String? {
            guard let id = id?.nonempty else { return nil }
            return names?[id]?.name ?? (id == startedID ? startedName : nil) ?? id
        }
        let stamp = RuntimeStamp(
            runtime: runtime, model: model,
            modelName: name(model, known?.modelOptionMetadata, startedID: started?.started?.model,
                            startedName: started?.started?.modelName),
            thinking: thinking)
        let thinkingName = name(thinking, known?.thinkingOptionMetadata, startedID: started?.started?.thinking,
                                startedName: started?.started?.thinkingName)
        let permissionName = name(permission, known?.permissionOptionMetadata, startedID: started?.permission,
                                  startedName: started?.permissionName)
        let modelPart = [HarnessModelLabel.modelName(stamp), thinkingName].compactMap { $0 }.joined(separator: " ")
        let parts = [modelPart.nonempty, permissionName].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }
}

/// A Woven session the chat or channel chat started: its harness's logo in a
/// ring of its status's color, its title, the model, thinking level and
/// permission it runs with, where it stands, how long it has worked, and the
/// start of its newest message. Clicking it opens the session; while it
/// runs, hovering offers Stop.
struct ConversationSubagentCard: View {
    let summary: SubagentSummary
    @Environment(\.openWorkspaceConversation) private var open
    @Environment(\.workspaceApplicationModel) private var model
    @Environment(\.startedSessionNoun) private var noun
    @State private var hovered = false

    var body: some View {
        HStack(alignment: .top, spacing: ConversationMetrics.iconGap) {
            SubagentLogo(runtime: summary.runtime, status: summary.status, size: 14)
                .frame(width: 26, height: 26)
            VStack(alignment: .leading, spacing: ConversationMetrics.hair) {
                HStack(alignment: .firstTextBaseline, spacing: ConversationMetrics.labelGap) {
                    Text(summary.title)
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(WovenPalette.foreground)
                        .lineLimit(1)
                    Spacer(minLength: ConversationMetrics.rowGap)
                    if hovered && summary.status?.runs == true {
                        ConversationTextButton("Stop") {
                            Task { await model?.workspace.stopTurn(of: summary.id) }
                        }
                        .help("Stop this \(noun)")
                    }
                    SubagentStatusLabel(status: summary.status)
                    SubagentElapsed(worked: summary.worked, since: summary.since)
                }
                if let configuration = summary.configuration {
                    Text(configuration)
                        .font(.system(size: 11.5))
                        .foregroundStyle(WovenPalette.mutedForeground)
                        .lineLimit(1)
                }
                if let preview = summary.preview?.nonempty {
                    Text(preview)
                        .font(.system(size: 12))
                        .foregroundStyle(WovenPalette.mutedForeground)
                        .lineLimit(1)
                }
            }
        }
        .padding(.horizontal, ConversationMetrics.blockInset)
        .padding(.vertical, ConversationMetrics.rowGap + ConversationMetrics.hair)
        .background(RoundedRectangle(cornerRadius: ConversationMetrics.blockRadius, style: .continuous)
            .fill(hovered ? WovenPalette.foreground.opacity(0.06) : WovenPalette.muted))
        .contentShape(RoundedRectangle(cornerRadius: ConversationMetrics.blockRadius, style: .continuous))
        .onTapGesture { open(summary.id) }
        .onHover { hovered = $0 }
        .help("Open this \(noun)")
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isButton)
        .accessibilityAction { open(summary.id) }
    }
}

/// A subagent's harness logo in a thin ring of its status's color.
struct SubagentLogo: View {
    let runtime: RuntimeKind?
    let status: SubagentStatus?
    var size: CGFloat = 14

    var body: some View {
        ZStack {
            Circle().strokeBorder(status?.ring ?? WovenPalette.mutedForeground.opacity(0.5), lineWidth: 1.5)
            if let kind = runtime.flatMap(AgentRuntimeKind.init(runtime:)) {
                HarnessLogoIcon(logo: HarnessLogo(runtimeKind: kind), size: size)
            } else {
                LucideIcon(glyph: .messageSquare, size: size - 2)
                    .foregroundStyle(WovenPalette.mutedForeground)
            }
        }
        .accessibilityHidden(true)
    }
}

/// Where a subagent stands, in words: a warning capsule while it waits,
/// danger's ink when it failed, else muted.
struct SubagentStatusLabel: View {
    let status: SubagentStatus?

    var body: some View {
        if let status {
            if status.waits {
                Text(status.label)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(WovenPalette.warning)
                    .padding(.horizontal, ConversationMetrics.labelGap)
                    .padding(.vertical, ConversationMetrics.hair)
                    .background(Capsule().fill(WovenPalette.warning.opacity(0.14)))
                    .lineLimit(1)
            } else {
                Text(status.label)
                    .font(.system(size: 11.5))
                    .foregroundStyle(status == .failed ? WovenPalette.danger : WovenPalette.mutedForeground)
                    .lineLimit(1)
            }
        }
    }
}

/// How long a subagent has worked: its finished turns, and the one under
/// way counted each second while it runs.
struct SubagentElapsed: View {
    let worked: TimeInterval
    let since: Date?

    var body: some View {
        if let since {
            TimelineView(.periodic(from: .now, by: 1)) { context in
                text(worked + context.date.timeIntervalSince(since))
            }
        } else if worked >= 1 {
            text(worked)
        }
    }

    private func text(_ interval: TimeInterval) -> some View {
        Text(Self.elapsed(interval))
            .font(.system(size: 11.5).monospacedDigit())
            .foregroundStyle(WovenPalette.mutedForeground)
            .lineLimit(1)
    }

    /// 12s, 4m, 1.3h, then whole hours from ten on.
    static func elapsed(_ interval: TimeInterval) -> String {
        let seconds = max(0, interval)
        if seconds < 60 { return "\(Int(seconds))s" }
        let minutes = seconds / 60
        if minutes < 60 { return "\(Int(minutes))m" }
        if minutes < 600 { return String(format: "%.1fh", (minutes / 60 * 10).rounded(.down) / 10) }
        return "\(Int(minutes / 60))h"
    }
}
