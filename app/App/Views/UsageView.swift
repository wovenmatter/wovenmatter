import SwiftUI

struct UsageView: View {
    @Environment(\.wovenTheme) private var theme
    @Bindable var model: ApplicationModel
    var reservesRailControlSpace = false
    @AppStorage("wovenmatter.usage.page") private var page = UsageSection.analytics
    @AppStorage("wovenmatter.usage.chart-style") private var chartStyle = UsageChartStyle.lines
    @AppStorage("wovenmatter.usage.chart-metric") private var chartMetric = UsageChartMetric.tokens
    @State private var range: UsageTimeRange = {
        let rawValue = UserDefaults.standard.string(forKey: "wovenmatter.usage.range")
        return rawValue.flatMap(UsageTimeRange.init(rawValue:)) ?? .last30Days
    }()
    @State private var filters = UsageAnalyticsFilters()
    @State private var resourceRefresh = 0

    var body: some View {
        VStack(spacing: 0) {
            header
            if page != .resources, let error = model.usage.error {
                UsageErrorBanner(text: error)
                    .padding(.horizontal, 20)
                    .padding(.top, 12)
            }
            switch page {
            case .analytics:
                // Before the first snapshot arrives, the full layout shows with placeholders.
                UsageAnalyticsPage(
                    snapshot: model.usage.analytics
                        ?? UsageAnalyticsSnapshot(range: range, generatedAt: Date(), samples: [], sources: []),
                    filters: $filters,
                    range: rangeSelectionBinding,
                    chartStyle: $chartStyle,
                    chartMetric: $chartMetric,
                    machines: model.usage.machines,
                    prices: model.usage.prices,
                    isRefreshing: model.usage.isRefreshing || model.usage.analytics == nil,
                    retryPrices: { Task { await model.usage.loadPrices(force: true) } }
                )
            case .limits, .resources:
                ScrollView {
                    Group {
                        if page == .resources {
                            UsageResourcePage(model: model, refresh: resourceRefresh)
                        } else if model.usage.analytics != nil {
                            UsageLimitsPage(
                                accounts: UsageLimitsPage.accounts(
                                    from: model.usage.limits?.accounts ?? [],
                                    isRefreshingLimits: model.usage.isRefreshingLimits,
                                    error: model.usage.error
                                ),
                                unreached: model.usage.limits?.unreached ?? []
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
                .id(page)
                .scrollIndicators(.never)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(theme.palette.workspace)
        // Opening Resources alone never reads usage history or provider accounts.
        .task(id: page == .resources) {
            if page != .resources { await model.usage.refresh(range: range) }
        }
        .onChange(of: page) { previous, current in
            if previous == .limits, current == .analytics {
                Task { await model.usage.refresh(range: range) }
            }
        }
        .task(id: page == .analytics && chartMetric == .apiEstimate) {
            if page == .analytics, chartMetric == .apiEstimate { await model.usage.loadPrices() }
        }
    }

    private var header: some View {
        ViewThatFits(in: .horizontal) {
            headerRow(inlineSelector: true)
            VStack(spacing: 0) {
                headerRow(inlineSelector: false)
                selector
            }
        }
    }

    private var selector: some View {
        WovenSegmentedSelector(options: UsageSection.allCases, selection: $page) { $0.title }
            .frame(width: 248)
    }

    private func headerRow(inlineSelector: Bool) -> some View {
        let isRefreshing = page != .resources && model.usage.isRefreshing
        return HStack(spacing: 14) {
            Text("Usage")
                .font(.system(size: 16, weight: .semibold))
                .tracking(-0.2)
            if inlineSelector { selector }
            Spacer(minLength: 8)
            if page == .resources {
                ViewThatFits {
                    Text("Refreshes every 5 seconds")
                    Text("Every 5s")
                }
                .font(.system(size: 11))
                .foregroundStyle(WovenPalette.mutedForeground)
            } else if page == .limits {
                ManageAccountsLink()
            } else if let analytics = model.usage.analytics, !analytics.sources.isEmpty {
                // An empty placeholder has no sources, and hasn't really been updated.
                Text("Updated \(analytics.generatedAt, format: .relative(presentation: .named))")
                    .font(.system(size: 11))
                    .foregroundStyle(WovenPalette.mutedForeground)
                    .lineLimit(1)
            }
            Button {
                if page == .resources {
                    resourceRefresh += 1
                    return
                }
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
                    if isRefreshing {
                        ProgressView().controlSize(.small)
                    } else {
                        LucideIcon(glyph: .rotate, size: 14)
                    }
                }
                .frame(width: 28, height: 28)
                .contentShape(Rectangle())
            }
            .buttonStyle(WovenIconButtonStyle())
            .disabled(isRefreshing)
            .help("Refresh")
            .accessibilityLabel(isRefreshing ? "Refreshing" : "Refresh")
        }
        // Leave room for the account link on every tab so changing tabs
        // never moves the selector between rows.
        .frame(minWidth: inlineSelector ? 610 : nil)
        // The reveal-rail buttons float over this corner when a sidebar is hidden.
        .padding(.horizontal, reservesRailControlSpace ? 60 : 20)
        .frame(minHeight: reservesRailControlSpace ? 60 : 54)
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
