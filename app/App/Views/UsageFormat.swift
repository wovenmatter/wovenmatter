import SwiftUI

// The Usage pages' shared parts: the Mac's Usage and the iPhone and iPad app's both use them.

struct UsageSectionHeading: View {
    let title: String

    var body: some View {
        Text(title)
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(WovenPalette.mutedForeground)
    }
}

/// A provider's identity mark. Text beside it always names the provider too.
struct UsageProviderSwatch: View {
    let provider: ProviderKind

    var body: some View {
        RoundedRectangle(cornerRadius: 2.5, style: .continuous)
            .fill(provider.usageColor)
            .frame(width: 9, height: 9)
            .accessibilityHidden(true)
    }
}

/// Number and time formatting shared by the Usage pages.
enum UsageFormat {
    static func tokens(_ value: Int64) -> String {
        let magnitude = Double(value)
        if magnitude >= 1_000_000_000 { return String(format: "%.1fB", magnitude / 1_000_000_000) }
        if magnitude >= 1_000_000 { return String(format: "%.1fM", magnitude / 1_000_000) }
        if magnitude >= 1_000 { return String(format: "%.1fK", magnitude / 1_000) }
        return value.formatted()
    }

    /// Axis ticks are round, so a trailing .0 is noise.
    static func tokensAxis(_ value: Double) -> String {
        tokens(Int64(value.rounded())).replacingOccurrences(of: ".0", with: "")
    }

    static func usd(_ value: Double) -> String {
        if value > 0, value < 0.01 { return "<$0.01" }
        return value.formatted(.currency(code: "USD").precision(.fractionLength(2)))
    }

    static func usdCompact(_ value: Double) -> String {
        if value >= 1_000 { return usdAxis(value) }
        if value >= 100 { return value.formatted(.currency(code: "USD").precision(.fractionLength(0))) }
        return usd(value)
    }

    static func usdAxis(_ value: Double) -> String {
        if value >= 1_000_000 {
            return "$" + String(format: "%.1fM", value / 1_000_000).replacingOccurrences(of: ".0", with: "")
        }
        if value >= 1_000 {
            return "$" + String(format: "%.1fK", value / 1_000).replacingOccurrences(of: ".0", with: "")
        }
        return value.rounded() == value
            ? value.formatted(.currency(code: "USD").precision(.fractionLength(0)))
            : usd(value)
    }

    /// Direct spend keeps a third decimal below a dollar, where small charges add up.
    static func currency(_ value: Double) -> String {
        value.formatted(.currency(code: "USD").precision(.fractionLength(value < 1 ? 3 : 2)))
    }

    static func money(_ micros: Int64, currency: String) -> String {
        (Double(micros) / 1_000_000).formatted(.currency(code: currency).precision(.fractionLength(2)))
    }

    static func percent(_ fraction: Double) -> String {
        "\(Int((fraction * 100).rounded()))%"
    }

    static func count(_ count: Int, unit: String) -> String {
        "\(count.formatted()) \(unit)\(count == 1 ? "" : "s")"
    }

    static func sentenceCase(_ value: String) -> String {
        guard let first = value.first else { return value }
        return first.uppercased() + String(value.dropFirst())
    }

    static func resetText(_ date: Date, now: Date, calendar: Calendar = .current) -> String {
        let seconds = date.timeIntervalSince(now)
        guard seconds > 0 else { return "Resets soon" }
        let minutes = Int((seconds / 60).rounded(.up))
        if minutes < 60 { return "Resets in \(minutes)m" }
        if minutes < 24 * 60 {
            let remainder = minutes % 60
            return remainder == 0
                ? "Resets in \(minutes / 60)h"
                : "Resets in \(minutes / 60)h \(remainder)m"
        }
        if seconds < 7 * 24 * 60 * 60 {
            return "Resets \(date.formatted(.dateTime.weekday(.abbreviated).hour(.defaultDigits(amPM: .abbreviated))))"
        }
        return "Resets \(date.formatted(.dateTime.month(.abbreviated).day()))"
    }
}

extension ProviderKind {
    /// The short name used across the Usage pages.
    var usageName: String {
        switch self {
        case .codex: "Codex"
        case .claude: "Claude"
        case .grok: "Grok"
        case .cursor: "Cursor"
        case .openCodeGo: "OpenCode Go"
        case .openRouter: "OpenRouter"
        case .antigravity: "Antigravity"
        case .unknown: "Unknown"
        }
    }

    var usageColor: Color {
        switch self {
        case .codex: WovenPalette.usageGreen
        case .claude: WovenPalette.usageOrange
        case .grok: WovenPalette.usageTeal
        case .cursor: WovenPalette.usageBlue
        case .openCodeGo: WovenPalette.usagePurple
        case .openRouter: WovenPalette.usagePink
        case .antigravity: WovenPalette.usageAmber
        case .unknown: WovenPalette.usageUnknown
        }
    }
}
