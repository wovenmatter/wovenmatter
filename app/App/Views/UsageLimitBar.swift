import SwiftUI

enum UsageLimitPace {
    /// Where even spending would be, as the share of the window still to come.
    /// A remaining bar shorter than this is running ahead of pace.
    static func remainingFraction(of window: ProviderQuotaWindow, now: Date) -> Double? {
        guard let resetsAt = window.resetsAt,
              let minutes = window.windowMinutes,
              minutes > 0 else { return nil }
        let length = TimeInterval(minutes) * 60
        let remaining = resetsAt.timeIntervalSince(now)
        guard remaining >= 0, remaining <= length else { return nil }
        return remaining / length
    }
}

/// What is left in a limit, with a tick where even spending would be.
struct UsageLimitBar: View {
    @Environment(\.wovenTheme) private var theme
    /// Nil when the provider did not report usage, so no fill suggests a known amount.
    let remaining: Double?
    let pace: Double?
    let color: Color

    var body: some View {
        GeometryReader { geometry in
            let width = geometry.size.width
            ZStack(alignment: .leading) {
                Capsule()
                    .fill(WovenPalette.muted)
                    .frame(height: 6)
                if let remaining, remaining > 0 {
                    Capsule()
                        .fill(color)
                        .frame(width: max(6, width * remaining), height: 6)
                }
                if let pace {
                    // The surface-colored edge keeps the tick readable over the fill.
                    RoundedRectangle(cornerRadius: 1)
                        .fill(WovenPalette.foreground)
                        .frame(width: 2, height: 12)
                        .padding(.horizontal, 1.5)
                        .background(theme.palette.workspace)
                        .offset(x: min(max(0, width * pace - 2.5), max(0, width - 5)))
                }
            }
            .frame(height: geometry.size.height)
        }
        .frame(height: 12)
        .frame(minWidth: 60, maxWidth: .infinity)
        .accessibilityHidden(true)
    }
}
