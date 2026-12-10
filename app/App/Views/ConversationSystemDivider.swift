import SwiftUI

/// A quiet rule across the transcript's column with a label in its middle,
/// for what happened to the chat rather than in it: its context handed to
/// another harness, its model changed. The label and what follows it are
/// one size below the reply, in muted ink, or in danger's when it failed.
/// A symbol may lead the label, and an action makes the middle a button.
struct ConversationSystemDivider<Detail: View>: View {
    enum Tone {
        case neutral
        case danger
    }

    let label: String
    /// An SF Symbol before the label.
    var symbol: String? = nil
    var tone: Tone = .neutral
    /// What clicking the label does; without one it is only read.
    var action: (() -> Void)? = nil
    @ViewBuilder var detail: Detail

    private var ink: Color { tone == .danger ? WovenPalette.danger : WovenPalette.mutedForeground }

    var body: some View {
        HStack(spacing: ConversationMetrics.rowGap) {
            rule
            Group {
                if let action {
                    Button(action: action) { middle }
                        .buttonStyle(.plain)
                } else {
                    middle
                }
            }
            .layoutPriority(1)
            rule
        }
        .accessibilityElement(children: .combine)
    }

    private var middle: some View {
        HStack(spacing: ConversationMetrics.labelGap) {
            if let symbol {
                Image(systemName: symbol)
                    .font(.system(size: 10.5, weight: .medium))
                    .accessibilityHidden(true)
            }
            Text(label)
                .fontWeight(.medium)
                .lineLimit(1)
                .layoutPriority(1)
            detail
        }
        .font(.system(size: 11.5))
        .foregroundStyle(ink)
        .contentShape(Rectangle())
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
    init(label: String, symbol: String? = nil, tone: Tone = .neutral, action: (() -> Void)? = nil) {
        self.init(label: label, symbol: symbol, tone: tone, action: action) { EmptyView() }
    }
}
