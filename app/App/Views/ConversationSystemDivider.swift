import SwiftUI

/// A quiet rule across the transcript's column with a label in its middle,
/// for what happened to the chat rather than in it: its context handed to
/// another harness, its model changed. The label and what follows it are
/// one size below the reply, in muted ink, or in danger's when it failed.
struct ConversationSystemDivider<Detail: View>: View {
    enum Tone {
        case neutral
        case danger
    }

    let label: String
    var tone: Tone = .neutral
    @ViewBuilder var detail: Detail

    private var ink: Color { tone == .danger ? WovenPalette.danger : WovenPalette.mutedForeground }

    var body: some View {
        HStack(spacing: ConversationMetrics.rowGap) {
            rule
            HStack(spacing: ConversationMetrics.labelGap) {
                Text(label)
                    .fontWeight(.medium)
                    .lineLimit(1)
                    .layoutPriority(1)
                detail
            }
            .font(.system(size: 11.5))
            .foregroundStyle(ink)
            .layoutPriority(1)
            rule
        }
        .accessibilityElement(children: .combine)
    }

    private var rule: some View {
        Rectangle()
            .fill(tone == .danger ? WovenPalette.danger.opacity(0.35) : WovenPalette.foreground.opacity(0.10))
            .frame(minWidth: ConversationMetrics.entryGap, maxWidth: .infinity)
            .frame(height: 1)
            .accessibilityHidden(true)
    }
}

extension ConversationSystemDivider where Detail == EmptyView {
    init(label: String, tone: Tone = .neutral) {
        self.init(label: label, tone: tone) { EmptyView() }
    }
}
