import SwiftUI
import WovenProtocol

/// Where a chat's context went to another harness (`Notice.harnessSwitched`):
/// "Context handoff  [logo] Model → [logo] Model", in danger's ink when the
/// other harness could not start. Its tooltip says it in words.
struct HarnessHandoffDivider: View {
    let notice: Notice

    var body: some View {
        ConversationSystemDivider(label: "Context handoff", tone: notice.handoff?.failed == true ? .danger : .neutral) {
            HarnessChange(from: notice.from, to: notice.to)
        }
        .help(notice.text)
    }
}

/// Where the chat's model or thinking level changed on its harness
/// (`Notice.modelChanged`): only what changed, "GPT-5 high → GPT-5 mini low".
struct ModelChangeDivider: View {
    let notice: Notice

    var body: some View {
        ConversationSystemDivider(label: Self.change(notice))
            .help(notice.text)
    }

    static func change(_ notice: Notice) -> String {
        guard let from = notice.from, let to = notice.to else { return notice.text }
        return "\(describe(from)) → \(describe(to))"
    }

    private static func describe(_ stamp: RuntimeStamp) -> String {
        let parts = [HarnessModelLabel.modelName(stamp), stamp.thinkingName ?? stamp.thinking].compactMap { $0?.nonempty }
        return parts.isEmpty ? "Default" : parts.joined(separator: " ")
    }
}

/// Above the composer while a harness picked for the chat waits for its next
/// message: "Context handoff pending  [logo] Model → [logo] Model", and a
/// button that keeps the chat where it is.
struct HarnessHandoffPendingRow: View {
    @Environment(\.wovenTheme) private var theme
    let from: RuntimeStamp?
    let to: RuntimeStamp
    let onCancel: () -> Void

    var body: some View {
        HStack(spacing: ConversationMetrics.rowGap) {
            Text("Context handoff pending")
                .fontWeight(.medium)
                .lineLimit(1)
                .layoutPriority(1)
            HarnessChange(from: from, to: to)
            Spacer(minLength: 0)
            Button(action: onCancel) {
                Image(systemName: "xmark")
                    .font(.system(size: 10, weight: .semibold))
                    .frame(width: ConversationMetrics.actionRowHeight, height: ConversationMetrics.actionRowHeight)
                    .contentShape(Rectangle())
            }
            .buttonStyle(WovenIconButtonStyle())
            .help(from.map { "Stay with \(HarnessModelLabel.harnessName($0.runtime))" } ?? "Stay with this harness")
            .accessibilityLabel("Cancel the handoff")
        }
        .font(.system(size: 12.5))
        .foregroundStyle(WovenPalette.mutedForeground)
        .padding(.leading, 12)
        .padding(.trailing, ConversationMetrics.tight)
        .frame(maxWidth: .infinity, minHeight: 32, alignment: .leading)
        // Like the other notices above the composer: on the window's colour
        // under their tint, so the chat scrolling beneath never shows through.
        .background(theme.palette.themeWhisper,
                    in: RoundedRectangle(cornerRadius: WovenMetrics.controlRadius, style: .continuous))
        .background(WovenPalette.background,
                    in: RoundedRectangle(cornerRadius: WovenMetrics.controlRadius, style: .continuous))
        .conversationCoverSnapshot(radius: WovenMetrics.controlRadius)
        .accessibilityIdentifier("context-handoff-pending")
    }
}

/// "[logo] Model → [logo] Model", either side left out when unknown.
private struct HarnessChange: View {
    let from: RuntimeStamp?
    let to: RuntimeStamp?

    var body: some View {
        HStack(spacing: ConversationMetrics.labelGap) {
            if let from { HarnessModelLabel(stamp: from) }
            if from != nil, to != nil {
                Image(systemName: "arrow.right")
                    .font(.system(size: 9, weight: .semibold))
                    .accessibilityLabel("to")
            }
            if let to { HarnessModelLabel(stamp: to) }
        }
    }
}
