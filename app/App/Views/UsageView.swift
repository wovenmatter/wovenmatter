import SwiftUI

enum UsagePage: String, CaseIterable, Identifiable {
    case analytics
    case limits

    var id: String { rawValue }

    var title: String {
        switch self {
        case .analytics: "Analytics"
        case .limits: "Limits"
        }
    }
}

struct UsageView: View {
    @Environment(\.wovenTheme) private var theme
    @Bindable var model: ApplicationModel
    var reservesRailControlSpace = false
    @AppStorage("wovenmatter.usage.page") private var page = UsagePage.analytics
    @AppStorage("wovenmatter.usage.chart-style") private var chartStyle = UsageChartStyle.lines
    @AppStorage("wovenmatter.usage.chart-metric") private var chartMetric = UsageChartMetric.tokens
    @State private var range: UsageTimeRange = {
        let rawValue = UserDefaults.standard.string(forKey: "wovenmatter.usage.range")
        return rawValue.flatMap(UsageTimeRange.init(rawValue:)) ?? .last30Days
    }()
    @State private var filters = UsageAnalyticsFilters()

    var body: some View {
        VStack(spacing: 0) {
            header
            if let error = model.usage.error {
                UsageErrorBanner(text: error)
                    .padding(.horizontal, 20)
                    .padding(.top, 12)
            }
            switch page {
            case .analytics:
                // Before the first snapshot arrives, the full layout shows with placeholders.
                UsageAnalyticsPage(
                    snapshot: model.usage.snapshot?.analytics
                        ?? UsageAnalyticsSnapshot(range: range, generatedAt: Date(), samples: [], sources: []),
                    filters: $filters,
                    range: rangeSelectionBinding,
                    chartStyle: $chartStyle,
                    chartMetric: $chartMetric,
                    machines: model.usage.machines,
                    prices: model.usage.prices,
                    isRefreshing: model.usage.isRefreshing || model.usage.snapshot == nil,
                    retryPrices: { Task { await model.usage.loadPrices(force: true) } }
                )
            case .limits:
                ScrollView {
                    Group {
                        if let snapshot = model.usage.snapshot {
                            UsageLimitsPage(
                                accounts: UsageLimitsPage.accounts(
                                    from: snapshot,
                                    isRefreshingLimits: model.usage.isRefreshingLimits,
                                    error: model.usage.error
                                ),
                                unreached: snapshot.limitsUnreached
                            )
                        } else {
                            UsageLimitsPlaceholder()
                        }
                    }
                    .frame(maxWidth: 880, alignment: .leading)
                    .padding(.horizontal, 24)
                    .padding(.vertical, 20)
                    .frame(maxWidth: .infinity)
                }
                .scrollIndicators(.never)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(theme.palette.workspace)
        .task {
            await model.usage.destinationAppeared(range: range)
        }
        // Prices download only after the person chooses API estimates.
        .task(id: chartMetric) {
            if chartMetric == .apiEstimate { await model.usage.loadPrices() }
        }
    }

    private var header: some View {
        HStack(spacing: 14) {
            Text("Usage")
                .font(.system(size: 16, weight: .semibold))
                .tracking(-0.2)
            WovenSegmentedSelector(
                options: UsagePage.allCases,
                selection: pageBinding
            ) { $0.title }
            .frame(width: 168)
            Spacer(minLength: 8)
            if page == .limits {
                ManageAccountsLink()
            } else if let analytics = model.usage.snapshot?.analytics, !analytics.sources.isEmpty {
                // An empty placeholder has no sources, and hasn't really been updated.
                Text("Updated \(analytics.generatedAt, format: .relative(presentation: .named))")
                    .font(.system(size: 11))
                    .foregroundStyle(WovenPalette.mutedForeground)
                    .lineLimit(1)
            }
            Button {
                Task {
                    async let usage: Void = model.usage.refresh(
                        range: range,
                        refreshLimits: page == .limits
                    )
                    if page == .analytics, chartMetric == .apiEstimate {
                        await model.usage.loadPrices(force: true)
                    }
                    await usage
                }
            } label: {
                Group {
                    if model.usage.isRefreshing {
                        ProgressView().controlSize(.small)
                    } else {
                        LucideIcon(glyph: .rotate, size: 14)
                    }
                }
                .frame(width: 28, height: 28)
                .contentShape(Rectangle())
            }
            .buttonStyle(WovenIconButtonStyle())
            .disabled(model.usage.isRefreshing)
            .help("Refresh")
            .accessibilityLabel(model.usage.isRefreshing ? "Refreshing" : "Refresh")
        }
        // The reveal-rail buttons float over this corner when a sidebar is hidden.
        .padding(.horizontal, reservesRailControlSpace ? 60 : 20)
        .frame(minHeight: reservesRailControlSpace ? 60 : 54)
    }

    private var pageBinding: Binding<UsagePage> {
        Binding(
            get: { page },
            set: { value in
                page = value
                if value == .analytics {
                    Task { await model.usage.analyticsSelected(range: range) }
                }
            }
        )
    }

    private var rangeSelectionBinding: Binding<UsageTimeRange> {
        Binding(
            get: { range },
            set: { value in
                guard value != range else { return }
                range = value
                UserDefaults.standard.set(value.rawValue, forKey: "wovenmatter.usage.range")
                Task {
                    await model.usage.refresh(range: value)
                }
            }
        )
    }
}

private struct UsageErrorBanner: View {
    let text: String

    var body: some View {
        HStack(alignment: .top, spacing: 9) {
            LucideIcon(glyph: .alertTriangle, size: 14)
                .foregroundStyle(WovenPalette.danger)
                .padding(.top, 1)
            Text(text)
                .font(.system(size: 11.5))
                .foregroundStyle(WovenPalette.danger)
            Spacer()
        }
        .padding(12)
        .background(WovenPalette.danger.opacity(0.07))
        .clipShape(RoundedRectangle(cornerRadius: WovenMetrics.controlRadius, style: .continuous))
    }
}
