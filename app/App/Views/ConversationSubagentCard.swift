import SwiftUI
import WovenProtocol

/// A Woven session the chat started as its subagent: its harness's logo in a
/// ring of its status's color, its title, the model, thinking level and
/// permission it runs with, where it stands, how long it has run, and the
/// start of its newest message. Clicking it opens the subagent; while it
/// runs, hovering offers Stop.
struct ConversationSubagentCard: View {
    let child: AgentRunSubagent
    let session: AgentRunSubagent.WovenSession
    @Environment(\.openWorkspaceConversation) private var open
    @Environment(\.workspaceApplicationModel) private var model
    @State private var hovered = false

    private enum Status {
        case working, approval, input, done, failed, stopped, unknown
    }

    private var status: Status {
        switch child.state {
        case "running": .working
        case "blocked": session.awaiting == .approval ? .approval : .input
        case "completed": .done
        case "failed": .failed
        case "stopped": .stopped
        default: .unknown
        }
    }

    private var statusLabel: String? {
        switch status {
        case .working: "Working"
        case .approval: "Needs approval"
        case .input: "Needs input"
        case .done: "Done"
        case .failed: "Failed"
        case .stopped: "Stopped"
        case .unknown: nil
        }
    }

    private var ring: Color {
        switch status {
        case .working: WovenPalette.primary
        case .approval, .input: WovenPalette.warning
        case .done: WovenPalette.success
        case .failed: WovenPalette.danger
        case .stopped, .unknown: WovenPalette.mutedForeground.opacity(0.5)
        }
    }

    private var runs: Bool { status == .working || status == .approval || status == .input }

    var body: some View {
        HStack(alignment: .top, spacing: ConversationMetrics.iconGap) {
            logo
            VStack(alignment: .leading, spacing: ConversationMetrics.hair) {
                HStack(alignment: .firstTextBaseline, spacing: ConversationMetrics.labelGap) {
                    Text(child.name?.nonempty ?? "Subagent")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(WovenPalette.foreground)
                        .lineLimit(1)
                    Spacer(minLength: ConversationMetrics.rowGap)
                    trailing
                }
                configuration
                if let preview = session.preview?.nonempty {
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
        .onTapGesture { open(session.id) }
        .onHover { hovered = $0 }
        .help("Open this subagent")
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isButton)
        .accessibilityAction { open(session.id) }
    }

    private var logo: some View {
        ZStack {
            Circle().strokeBorder(ring, lineWidth: 1.5)
            if let kind = session.runtime.flatMap(AgentRuntimeKind.init(runtime:)) {
                HarnessLogoIcon(logo: HarnessLogo(runtimeKind: kind), size: 14)
            } else {
                LucideIcon(glyph: .messageSquare, size: 12)
                    .foregroundStyle(WovenPalette.mutedForeground)
            }
        }
        .frame(width: 26, height: 26)
        .accessibilityHidden(true)
    }

    /// Model · thinking · permission, by the harness's logo where it has one.
    @ViewBuilder
    private var configuration: some View {
        let permission = session.permission?.nonempty.map { " · \($0)" } ?? ""
        HStack(spacing: 0) {
            if let runtime = session.runtime {
                HarnessModelLabel(stamp: RuntimeStamp(runtime: runtime, model: child.modelID, thinking: child.thinking), size: 11.5)
            } else if let model = child.modelID?.nonempty {
                Text(model)
            }
            Text(permission)
        }
        .font(.system(size: 11.5))
        .foregroundStyle(WovenPalette.mutedForeground)
        .lineLimit(1)
    }

    @ViewBuilder
    private var trailing: some View {
        HStack(spacing: ConversationMetrics.labelGap) {
            if hovered && runs {
                ConversationTextButton("Stop") {
                    Task { await model?.workspace.stopTurn(of: session.id) }
                }
                .help("Stop this subagent")
            }
            if let label = statusLabel {
                if status == .approval || status == .input {
                    Text(label)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(WovenPalette.warning)
                        .padding(.horizontal, ConversationMetrics.labelGap)
                        .padding(.vertical, ConversationMetrics.hair)
                        .background(Capsule().fill(WovenPalette.warning.opacity(0.14)))
                } else {
                    Text(label)
                        .font(.system(size: 11.5))
                        .foregroundStyle(status == .failed ? WovenPalette.danger : WovenPalette.mutedForeground)
                }
            }
            elapsed
        }
        .lineLimit(1)
    }

    /// Counts once a second while it runs; else from its start to its last end.
    @ViewBuilder
    private var elapsed: some View {
        if runs {
            TimelineView(.periodic(from: .now, by: 1)) { context in
                elapsedText(until: context.date)
            }
        } else if let end = session.endedAt, end > session.startedAt {
            elapsedText(until: end)
        }
    }

    private func elapsedText(until end: Date) -> some View {
        Text(Self.elapsed(end.timeIntervalSince(session.startedAt)))
            .font(.system(size: 11.5).monospacedDigit())
            .foregroundStyle(WovenPalette.mutedForeground)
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
