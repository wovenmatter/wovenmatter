import SwiftUI

// The Usage page's parts on iPhone and iPad, in the Mac report's order and
// wording, set in Dynamic Type.

/// A section's name, as Folders names its groups.
struct UsageHeading: View {
    let title: String

    var body: some View {
        Text(title)
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(WovenPalette.foreground)
            .accessibilityAddTraits(.isHeader)
    }
}

/// The range's total, tokens or the estimate, and what it is made of.
struct UsageHero: View {
    let summary: UsageAnalyticsSummary
    let estimate: UsageCostEstimate?
    let chartMetric: UsageChartMetric

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(chartMetric == .apiEstimate
                     ? (estimate.map { $0.hasPrice ? UsageFormat.usd($0.total) : "Unpriced" } ?? "–")
                     : UsageFormat.tokens(summary.tokens.totalTokens))
                    .font(.largeTitle.weight(.semibold).monospacedDigit())
                    .lineLimit(1)
                    .minimumScaleFactor(0.6)
                if chartMetric != .apiEstimate || estimate?.hasPrice != false {
                    Text(chartMetric == .apiEstimate ? "est." : "tokens")
                        .font(.subheadline)
                        .foregroundStyle(WovenPalette.mutedForeground)
                }
            }
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("usage-total")
            Text(detail)
                .font(.footnote)
                .foregroundStyle(WovenPalette.mutedForeground)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var detail: String {
        var parts = [UsageFormat.count(summary.sessions, unit: "session"), UsageFormat.count(summary.requests, unit: "model call")]
        if chartMetric == .apiEstimate { parts.insert("At API list prices, not your bill", at: 0) }
        if let cost = summary.costUSD { parts.append("\(UsageFormat.currency(cost)) direct spend") }
        if let estimate, estimate.unpricedTokens > 0 {
            parts.append("\(UsageFormat.percent(estimate.unpricedShare)) of tokens unpriced")
        }
        return parts.joined(separator: " · ")
    }
}

/// What a group of usage comes to: tokens, or the estimate (Unpriced, never $0).
enum UsageValue {
    static func text(_ samples: [UsageSample], table: UsageRateTable?, metric: UsageChartMetric) -> String {
        if metric == .apiEstimate, let table {
            let estimate = table.estimate(samples)
            return estimate.hasPrice ? UsageFormat.usd(estimate.total) : "Unpriced"
        }
        return UsageFormat.tokens(samples.reduce(.zero) { $0 + $1.tokens }.totalTokens)
    }
}

/// A provider or a machine that one tap hides or shows; hidden, its swatch is
/// hollow and its text muted, and it keeps its place.
struct UsageToggleRow: View {
    let title: String
    let detail: String?
    let color: Color
    let value: String?
    let isOn: Bool
    let toggle: () -> Void
    @ScaledMetric(relativeTo: .body) private var swatch: CGFloat = 11
    /// The Folders rows' icon column, so swatches line up with row icons.
    @ScaledMetric(relativeTo: .body) private var iconColumn: CGFloat = 26

    var body: some View {
        Button(action: toggle) {
            HStack(spacing: 12) {
                RoundedRectangle(cornerRadius: 3, style: .continuous)
                    .fill(isOn ? color : Color.clear)
                    .overlay {
                        if !isOn {
                            RoundedRectangle(cornerRadius: 3, style: .continuous)
                                .strokeBorder(WovenPalette.mutedForeground.opacity(0.55), lineWidth: 1)
                        }
                    }
                    .frame(width: swatch, height: swatch)
                    .frame(width: iconColumn)
                VStack(alignment: .leading, spacing: 1) {
                    Text(title)
                        .font(.body)
                        .foregroundStyle(isOn ? WovenPalette.foreground : WovenPalette.mutedForeground)
                        .lineLimit(1)
                    if let detail {
                        Text(detail).font(.caption).foregroundStyle(WovenPalette.mutedForeground).lineLimit(1)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                if let value {
                    Text(value)
                        .font(.subheadline.weight(isOn ? .semibold : .regular).monospacedDigit())
                        .foregroundStyle(isOn ? WovenPalette.foreground : WovenPalette.mutedForeground)
                }
            }
            .padding(.horizontal, 10)
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(FolderRowButtonStyle())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(title)
        .accessibilityValue([isOn ? "Shown" : "Hidden", value, detail].compactMap { $0 }.joined(separator: ", "))
        .accessibilityHint(isOn ? "Hides it from the report" : "Shows it in the report")
        .accessibilityAddTraits(.isToggle)
    }
}

/// One row of a breakdown: an agent or a model and what it used.
struct UsagePageGroup: Identifiable {
    /// What leads the row: an agent's logo, or a model's provider colour.
    enum Mark {
        case agent(AgentRuntimeKind?)
        case provider(ProviderKind)
    }

    let title: String
    let mark: Mark
    let summary: UsageAnalyticsSummary
    let estimate: UsageCostEstimate?

    var id: String { title }

    /// The samples grouped by `key`, largest first.
    static func grouped(_ samples: [UsageSample], table: UsageRateTable?, by key: (UsageSample) -> String,
                        mark: (String, [UsageSample]) -> Mark) -> [UsagePageGroup] {
        Dictionary(grouping: samples, by: key)
            .map { title, values in
                UsagePageGroup(title: title, mark: mark(title, values), summary: UsageAnalyticsSummary(samples: values),
                               estimate: table?.estimate(values))
            }
            .sorted {
                $0.summary.tokens.totalTokens == $1.summary.tokens.totalTokens
                    ? $0.title.localizedCaseInsensitiveCompare($1.title) == .orderedAscending
                    : $0.summary.tokens.totalTokens > $1.summary.tokens.totalTokens
            }
    }
}

/// By agent or By model: each row's name, sessions and calls, and its figure.
struct UsageGroupedRows: View {
    let title: String
    let groups: [UsagePageGroup]
    let metric: UsageChartMetric
    @Environment(\.wovenTheme) private var theme
    /// The Folders rows' icon column, so every list lines up.
    @ScaledMetric(relativeTo: .body) private var iconColumn: CGFloat = 26
    @ScaledMetric(relativeTo: .body) private var logo: CGFloat = 22
    @ScaledMetric(relativeTo: .body) private var swatch: CGFloat = 11

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            UsageHeading(title: title)
            VStack(spacing: 0) {
                ForEach(groups) { group in
                    HStack(spacing: 12) {
                        Group {
                            switch group.mark {
                            case .agent(let runtime): AgentIcon(runtime: runtime, size: logo)
                            case .provider(let provider):
                                RoundedRectangle(cornerRadius: 3, style: .continuous)
                                    .fill(provider.usageColor)
                                    .frame(width: swatch, height: swatch)
                            }
                        }
                        .frame(width: iconColumn)
                        .accessibilityHidden(true)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(group.title).font(.body).lineLimit(1)
                            Text(UsageFormat.count(group.summary.sessions, unit: "session") + " · "
                                 + UsageFormat.count(group.summary.requests, unit: "call"))
                                .font(.caption)
                                .foregroundStyle(WovenPalette.mutedForeground)
                                .lineLimit(1)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        figure(group)
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 8)
                    .frame(minHeight: 44)
                    .accessibilityElement(children: .combine)
                    if group.id != groups.last?.id {
                        Rectangle().fill(theme.palette.border).frame(height: 0.5).padding(.leading, 22 + iconColumn)
                    }
                }
            }
        }
    }

    @ViewBuilder private func figure(_ group: UsagePageGroup) -> some View {
        let tokens = UsageFormat.tokens(group.summary.tokens.totalTokens)
        if metric == .apiEstimate {
            VStack(alignment: .trailing, spacing: 1) {
                if let estimate = group.estimate, estimate.hasPrice {
                    Text(UsageFormat.usd(estimate.total)).font(.subheadline.weight(.semibold).monospacedDigit())
                } else {
                    Text("Unpriced").font(.subheadline).foregroundStyle(WovenPalette.mutedForeground)
                }
                Text(tokens).font(.caption.monospacedDigit()).foregroundStyle(WovenPalette.mutedForeground)
            }
        } else {
            Text(tokens).font(.subheadline.weight(.semibold).monospacedDigit())
        }
    }
}

/// Cached input, uncached input, cache writes and output (and their estimate),
/// in two columns over one neutral share bar.
struct UsageTokenBreakdown: View {
    let summary: UsageAnalyticsSummary
    let estimate: UsageCostEstimate?
    let modelCount: Int

    private struct Entry: Identifiable {
        let title: String
        let value: String
        let detail: String?
        var share: Double?
        var ink: Double?

        var id: String { title }
    }

    private var entries: [Entry] {
        if let estimate {
            let usd = { (value: Double) in estimate.hasPrice ? UsageFormat.usd(value) : "Unpriced" }
            var entries = [
                Entry(title: "Cached input", value: usd(estimate.cacheRead), detail: nil, share: estimate.cacheRead, ink: 0.28),
                Entry(title: "Uncached input", value: usd(estimate.input), detail: nil, share: estimate.input, ink: 0.6),
                Entry(title: "Cache writes", value: usd(estimate.cacheWrite), detail: nil, share: estimate.cacheWrite, ink: 0.42),
                Entry(title: "Output", value: usd(estimate.output), detail: nil, share: estimate.output, ink: 1),
            ]
            if estimate.reported > 0 {
                entries.append(Entry(title: "Reported", value: usd(estimate.reported), detail: "Not split by type",
                                     share: estimate.reported, ink: 0.76))
            }
            entries.append(Entry(title: "Cache savings", value: usd(estimate.cacheSavings), detail: "vs. uncached"))
            return entries
        }
        let tokens = summary.tokens
        let input = tokens.totalInputTokens
        let cacheShare = input > 0 ? "\(UsageFormat.percent(Double(tokens.cachedInputTokens) / Double(input))) of input" : nil
        return [
            Entry(title: "Cached input", value: UsageFormat.tokens(tokens.cachedInputTokens), detail: cacheShare,
                  share: Double(tokens.cachedInputTokens), ink: 0.28),
            Entry(title: "Uncached input", value: UsageFormat.tokens(tokens.inputTokens), detail: nil,
                  share: Double(tokens.inputTokens), ink: 0.6),
            Entry(title: "Cache writes", value: UsageFormat.tokens(tokens.cacheCreationTokens), detail: nil,
                  share: Double(tokens.cacheCreationTokens), ink: 0.42),
            Entry(title: "Output", value: UsageFormat.tokens(tokens.outputTokens),
                  detail: "\(UsageFormat.tokens(tokens.reasoningTokens)) reasoning", share: Double(tokens.outputTokens), ink: 1),
            Entry(title: "Model calls", value: summary.requests.formatted(),
                  detail: "Across \(UsageFormat.count(modelCount, unit: "model"))"),
        ]
    }

    var body: some View {
        let entries = entries
        VStack(alignment: .leading, spacing: 12) {
            LazyVGrid(columns: [GridItem(.flexible(), spacing: 12, alignment: .topLeading),
                                GridItem(.flexible(), spacing: 12, alignment: .topLeading)],
                      alignment: .leading, spacing: 14) {
                ForEach(entries) { entry in
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 5) {
                            if let ink = entry.ink {
                                RoundedRectangle(cornerRadius: 2, style: .continuous)
                                    .fill(WovenPalette.foreground.opacity(ink))
                                    .frame(width: 7, height: 7)
                            }
                            Text(entry.title).font(.caption).foregroundStyle(WovenPalette.mutedForeground).lineLimit(1)
                        }
                        Text(entry.value)
                            .font(.title3.weight(.semibold).monospacedDigit())
                            .lineLimit(1)
                            .minimumScaleFactor(0.75)
                        if let detail = entry.detail {
                            Text(detail).font(.caption2).foregroundStyle(WovenPalette.mutedForeground).lineLimit(1)
                        }
                    }
                    .accessibilityElement(children: .combine)
                }
            }
            shareBar(entries)
        }
        .accessibilityIdentifier("usage-breakdown")
    }

    private func shareBar(_ entries: [Entry]) -> some View {
        let segments = entries.filter { ($0.share ?? 0) > 0 }
        let total = segments.reduce(0) { $0 + ($1.share ?? 0) }
        return GeometryReader { geometry in
            let available = geometry.size.width - CGFloat(max(0, segments.count - 1)) * 2
            HStack(spacing: 2) {
                ForEach(segments) { segment in
                    Rectangle()
                        .fill(WovenPalette.foreground.opacity(segment.ink ?? 1))
                        .frame(width: max(2, available * CGFloat((segment.share ?? 0) / max(total, 1e-9))))
                }
            }
            .clipShape(Capsule())
        }
        .frame(height: 7)
        .accessibilityHidden(true)
    }
}

/// Where the graph would be, when the range has nothing to draw.
struct UsageEmptyRange: View {
    /// The range has usage, all of it hidden.
    let hasUsage: Bool
    /// iPhone or iPad.
    let device: String

    var body: some View {
        VStack(spacing: 6) {
            Text(hasUsage ? "Everything is hidden" : "No usage in this range")
                .font(.headline)
            Text(hasUsage
                 ? "Tap a provider or a machine below to show it again."
                 : "Your machines’ usage arrives here as they sync, and Quick Chat on this \(device) counts too.")
                .font(.footnote)
                .foregroundStyle(WovenPalette.mutedForeground)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, minHeight: 200)
        .accessibilityIdentifier("usage-empty")
    }
}

/// API estimates without the price list: loading, no machine online to give
/// it, or a download that failed.
struct UsagePricesUnavailable: View {
    let prices: UsagePriceState
    let anyMachineOnline: Bool
    let retry: () -> Void

    var body: some View {
        VStack(spacing: 8) {
            if !anyMachineOnline {
                Text("Model prices need a machine online")
                    .font(.headline)
                Text("API estimates use the public price list one of your machines downloads. None is online right now.")
                    .font(.footnote)
                    .foregroundStyle(WovenPalette.mutedForeground)
                    .multilineTextAlignment(.center)
            } else if prices.isLoading || prices.error == nil {
                ProgressView()
                Text("Loading model prices…")
                    .font(.footnote)
                    .foregroundStyle(WovenPalette.mutedForeground)
            } else {
                Text("Model prices couldn’t be downloaded")
                    .font(.headline)
                Text("API estimates need LiteLLM’s public price list. Your usage isn’t sent anywhere.")
                    .font(.footnote)
                    .foregroundStyle(WovenPalette.mutedForeground)
                    .multilineTextAlignment(.center)
                Button("Try again", action: retry)
                    .buttonStyle(WovenQuietButtonStyle())
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, minHeight: 200)
        .accessibilityIdentifier("usage-prices-unavailable")
    }
}

/// A read that failed, in the store's words.
struct UsageErrorNotice: View {
    let text: String

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            LucideIcon(glyph: .alertTriangle, size: 14).foregroundStyle(WovenPalette.danger)
            Text(text)
                .font(.footnote)
                .foregroundStyle(WovenPalette.danger)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .padding(12)
        .background(WovenPalette.danger.opacity(0.07),
                    in: RoundedRectangle(cornerRadius: WovenMetrics.controlRadius, style: .continuous))
        .accessibilityIdentifier("usage-error")
    }
}

/// The report's layout in muted blocks until the range is read, never zero.
struct UsageLoadingPlaceholder: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isDimmed = false

    var body: some View {
        VStack(alignment: .leading, spacing: 24) {
            VStack(alignment: .leading, spacing: 10) {
                block(width: 150, height: 34)
                block(width: 220, height: 11)
                block(width: nil, height: 220).padding(.top, 8)
            }
            ForEach(["Machines and devices", "By agent", "By model"], id: \.self) { title in
                VStack(alignment: .leading, spacing: 10) {
                    UsageHeading(title: title).foregroundStyle(WovenPalette.mutedForeground)
                    ForEach([120.0, 90, 140], id: \.self) { width in
                        HStack {
                            block(width: width, height: 11)
                            Spacer()
                            block(width: 44, height: 11)
                        }
                        .padding(.horizontal, 10)
                        .frame(minHeight: 32)
                    }
                }
            }
        }
        .opacity(isDimmed && !reduceMotion ? 0.5 : 1)
        .animation(reduceMotion ? nil : .easeInOut(duration: 1).repeatForever(autoreverses: true), value: isDimmed)
        .onAppear { isDimmed = true }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Reading usage")
        .accessibilityIdentifier("usage-loading")
    }

    private func block(width: CGFloat?, height: CGFloat) -> some View {
        RoundedRectangle(cornerRadius: min(height / 2, 6), style: .continuous)
            .fill(WovenPalette.muted)
            .frame(width: width, height: height)
            .frame(maxWidth: width == nil ? .infinity : nil, alignment: .leading)
    }
}
