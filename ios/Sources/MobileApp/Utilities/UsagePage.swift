import SwiftUI

/// Analytics reads synced usage from this device's core. Limits asks the
/// connected machines for live readings from their signed-in accounts.
struct UsagePage: View {
    @Bindable var model: MobileModel
    @Environment(\.scenePhase) private var scenePhase
    /// The Usage tab's root, rather than a page pushed onto a stack.
    var root = false
    // Shared with the Mac's Usage page, under the same keys.
    @AppStorage("wovenmatter.usage.page") private var page = UsageSection.analytics
    @AppStorage("wovenmatter.usage.chart-style") private var chartStyle = UsageChartStyle.lines
    @AppStorage("wovenmatter.usage.chart-metric") private var chartMetric = UsageChartMetric.tokens
    @State private var range: UsageTimeRange = {
        let rawValue = UserDefaults.standard.string(forKey: UsagePage.rangeKey)
        return rawValue.flatMap(UsageTimeRange.init(rawValue:)) ?? .last30Days
    }()
    /// Providers and machines tapped off, as the Mac's filter rows hide them.
    @State private var hiddenProviders: Set<ProviderKind> = []
    @State private var hiddenMachines: Set<String> = []

    static let rangeKey = "wovenmatter.usage.range"

    private var usage: UsageStore { model.app.usage }
    private var anyMachineOnline: Bool { model.app.machines.connectedMachines.contains(where: \.isOnline) }

    /// Nothing has been read yet for this range, as opposed to a range with no usage.
    private var isAwaitingData: Bool {
        guard let snapshot = usage.analytics else { return usage.error == nil }
        return snapshot.samples.isEmpty && snapshot.sources.isEmpty && usage.isRefreshing
    }

    private var isRefreshing: Bool {
        page == .limits ? usage.isRefreshingLimits : usage.isRefreshing
    }

    /// All tabs stay alive, even behind a page on their navigation stack.
    private var limitsVisible: Bool {
        scenePhase == .active && model.tab == .usage && page == .limits && model.paths[.usage]?.isEmpty != false
    }

    private struct LimitsKey: Equatable {
        let visible: Bool
        let machines: [Machine]
    }

    var body: some View {
        VStack(spacing: 0) {
            WovenSegmentedSelector(options: UsageSection.allCases, selection: $page) { $0.title }
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
                .frame(maxWidth: 760)
            ScrollView {
                VStack(alignment: .leading, spacing: 24) {
                    switch page {
                    case .analytics: analytics
                    case .limits: MobileUsageLimits(model: model)
                    }
                }
                .padding(.horizontal, 16)
                .padding(.top, 8)
                .padding(.bottom, 32)
                .frame(maxWidth: 760, alignment: .leading)
                .frame(maxWidth: .infinity)
            }
            .id(page)
            .scrollIndicators(.never)
            .refreshable { await refresh() }
            .accessibilityIdentifier("usage-page")
        }
        .mobilePageSurface()
        .mobilePageTitle("Usage", root: root) {
            Button { Task { await refresh() } } label: {
                Group {
                    if isRefreshing {
                        ProgressView()
                    } else {
                        Image(LucideGlyph.rotate.rawValue).renderingMode(.template)
                    }
                }
                .frame(minWidth: 44, minHeight: 44)
            }
            .disabled(isRefreshing || (page == .limits && !anyMachineOnline))
            .accessibilityLabel(isRefreshing ? "Refreshing" : "Refresh")
            .accessibilityIdentifier("usage-refresh")
        }
        // As a tab it is there from launch, so it reads once the device's core is connected.
        .task(id: model.deviceID != nil) {
            guard model.deviceID != nil else { return }
            await usage.refresh(range: range)
        }
        .task(id: chartMetric == .apiEstimate && anyMachineOnline) {
            if chartMetric == .apiEstimate, anyMachineOnline { await usage.loadPrices() }
        }
        .task(id: LimitsKey(visible: limitsVisible, machines: model.app.machines.connectedMachines)) {
            await usage.refreshDeviceLimits(on: model.app.machines.connectedMachines, visible: limitsVisible)
        }
    }

    @ViewBuilder private var analytics: some View {
        rangeSelector
        if let error = usage.error {
            UsageErrorNotice(text: error)
        }
        if isAwaitingData {
            UsageLoadingPlaceholder()
        } else {
            report
        }
    }

    private func refresh() async {
        if page == .limits {
            await usage.refreshDeviceLimits(on: model.app.machines.connectedMachines, visible: limitsVisible, force: true)
            return
        }
        async let read: Void = usage.refresh(range: range)
        if chartMetric == .apiEstimate, anyMachineOnline { await usage.loadPrices(force: true) }
        await read
    }

    // MARK: Range

    private var rangeSelector: some View {
        VStack(spacing: 6) {
            WovenSegmentedSelector(options: [.last7Days, .last30Days, .last90Days, .allTime], selection: rangeBinding,
                                   accessibilityLabel: \.label) { $0.compactLabel }
            WovenSegmentedSelector(options: [.last24Hours, .today, .yesterday], selection: rangeBinding,
                                   accessibilityLabel: \.label) { $0.compactLabel }
        }
        .accessibilityIdentifier("usage-range")
    }

    private var rangeBinding: Binding<UsageTimeRange> {
        Binding(
            get: { range },
            set: { value in
                guard value != range else { return }
                range = value
                UserDefaults.standard.set(value.rawValue, forKey: Self.rangeKey)
                Task { await usage.refresh(range: value) }
            }
        )
    }

    // MARK: Report

    @ViewBuilder private var report: some View {
        let snapshot = usage.analytics
            ?? UsageAnalyticsSnapshot(range: range, generatedAt: Date(), samples: [], sources: [])
        let table = chartMetric == .apiEstimate ? usage.prices.table : nil
        let all = snapshot.samples
        let samples = all.filter { !hiddenProviders.contains($0.provider) && !hiddenMachines.contains($0.machineID) }
        let summary = UsageAnalyticsSummary(samples: samples)
        let estimate = table?.estimate(samples)
        let metric: UsageChartMetric = table == nil ? .tokens : .apiEstimate

        VStack(alignment: .leading, spacing: 12) {
            UsageHero(summary: summary, estimate: estimate, chartMetric: chartMetric)
            chartControls
            if chartMetric == .apiEstimate, table == nil {
                UsagePricesUnavailable(prices: usage.prices, anyMachineOnline: anyMachineOnline) {
                    Task { await usage.loadPrices(force: true) }
                }
            } else if samples.isEmpty {
                UsageEmptyRange(hasUsage: !all.isEmpty, device: UIDevice.current.userInterfaceIdiom == .pad ? "iPad" : "iPhone")
            } else {
                UsageChart(data: chartData(samples, snapshot: snapshot, table: table), style: chartStyle, metric: metric)
            }
            providerLegend(all.filter { !hiddenMachines.contains($0.machineID) }, table: table, metric: metric)
        }
        if !samples.isEmpty {
            UsageTokenBreakdown(summary: summary, estimate: estimate,
                                modelCount: Set(samples.map(\.modelFamily)).count)
        }
        machinesSection(all.filter { !hiddenProviders.contains($0.provider) }, table: table, metric: metric)
        if !samples.isEmpty {
            UsageGroupedRows(title: "By agent", groups: Self.agents(samples, table: table), metric: metric)
                .accessibilityIdentifier("usage-agents")
            UsageGroupedRows(title: "By model", groups: Self.models(samples, table: table, metric: metric), metric: metric)
                .accessibilityIdentifier("usage-models")
        }
        footer
    }

    private var chartControls: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) {
                metricSelector
                styleSelector.frame(maxWidth: 150)
            }
            VStack(spacing: 6) {
                metricSelector
                styleSelector
            }
        }
    }

    private var metricSelector: some View {
        WovenSegmentedSelector(options: UsageChartMetric.allCases, selection: $chartMetric) { $0.title }
            .accessibilityIdentifier("usage-metric")
    }

    private var styleSelector: some View {
        WovenSegmentedSelector(options: UsageChartStyle.allCases, selection: $chartStyle) { $0.title }
            .accessibilityIdentifier("usage-style")
    }

    private func chartData(_ samples: [UsageSample], snapshot: UsageAnalyticsSnapshot, table: UsageRateTable?) -> UsageChartData {
        // The snapshot's own range, so old data never squeezes into a newly selected one while it loads.
        UsageChartData.build(samples: samples, range: snapshot.range, now: snapshot.generatedAt) { group in
            if let table { return table.estimate(group).total }
            return Double(group.reduce(.zero) { $0 + $1.tokens }.totalTokens)
        }
    }

    /// The graph's legend: one row per provider in the range, tapped to hide or show it.
    @ViewBuilder private func providerLegend(_ samples: [UsageSample], table: UsageRateTable?, metric: UsageChartMetric) -> some View {
        let present = Set(samples.map(\.provider)).union(hiddenProviders)
        let providers = ProviderKind.allCases.filter(present.contains)
        if !providers.isEmpty {
            VStack(spacing: 0) {
                ForEach(providers) { provider in
                    let group = samples.filter { $0.provider == provider }
                    let isOn = !hiddenProviders.contains(provider)
                    UsageToggleRow(title: provider.usageName, detail: nil, color: provider.usageColor,
                                   value: UsageValue.text(group, table: table, metric: metric), isOn: isOn) {
                        if hiddenProviders.remove(provider) == nil { hiddenProviders.insert(provider) }
                    }
                    .accessibilityIdentifier("usage-provider-\(provider.rawValue)")
                }
            }
        }
    }

    /// Every machine and device whose usage the page includes, tapped to hide
    /// or show it. One whose usage may be missing or old says why.
    @ViewBuilder private func machinesSection(_ samples: [UsageSample], table: UsageRateTable?, metric: UsageChartMetric) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            UsageHeading(title: "Machines and devices")
            VStack(spacing: 0) {
                ForEach(usage.machines) { machine in
                    let group = samples.filter { $0.machineID == machine.id }
                    let isOn = !hiddenMachines.contains(machine.id)
                    // This device's own usage is in its library from the start, never waiting.
                    let isThisDevice = machine.id == model.deviceID
                    UsageToggleRow(title: isThisDevice ? HomePlaces.deviceTitle : machine.name,
                                   detail: isThisDevice ? nil : machine.state.phoneDetail, color: WovenPalette.foreground,
                                   value: group.isEmpty ? nil : UsageValue.text(group, table: table, metric: metric),
                                   isOn: isOn) {
                        if hiddenMachines.remove(machine.id) == nil { hiddenMachines.insert(machine.id) }
                    }
                    .accessibilityIdentifier("usage-machine-\(machine.id)")
                }
                if !model.app.machines.isConnected {
                    Button { model.openConnect() } label: {
                        HomeRowLabel(title: "Connect a device", subtitle: "See usage across your machines.") {
                            HomeGlyph(glyph: .monitor)
                        }
                    }
                    .buttonStyle(HomeRowButtonStyle())
                    .accessibilityIdentifier("usage-connect-mac")
                }
            }
        }
        .accessibilityIdentifier("usage-machines")
    }

    private var footer: some View {
        VStack(alignment: .leading, spacing: 4) {
            if chartMetric == .apiEstimate, let fetchedAt = usage.prices.fetchedAt {
                Text("API estimates use public list prices from LiteLLM, updated \(Text(fetchedAt, format: .relative(presentation: .named))). They are not your bill.")
            }
            Text("Usage tracking saves totals and metadata, not prompts or chat contents.")
        }
        .font(.caption)
        .foregroundStyle(WovenPalette.mutedForeground)
        .fixedSize(horizontal: false, vertical: true)
        .accessibilityIdentifier("usage-footer")
    }

    // MARK: Groups

    /// Usage by harness, Quick Chat for a device's own Pi Durable.
    static func agents(_ samples: [UsageSample], table: UsageRateTable?) -> [UsagePageGroup] {
        UsagePageGroup.grouped(samples, table: table, by: \.harness) { harness, _ in
            .agent(harness == "Quick Chat" ? .defaultAgent : AgentRuntimeKind.allCases.first { $0.displayName == harness })
        }
    }

    /// Usage by model family, with its provider's colour, by estimate when estimates show.
    static func models(_ samples: [UsageSample], table: UsageRateTable?, metric: UsageChartMetric) -> [UsagePageGroup] {
        let groups = UsagePageGroup.grouped(samples, table: table, by: \.modelFamily) { _, values in
            .provider(values.first?.provider ?? .unknown)
        }
        guard metric == .apiEstimate else { return groups }
        return groups.sorted { ($0.estimate?.total ?? 0) > ($1.estimate?.total ?? 0) }
    }
}

private extension UsageMachineSyncState {
    /// Shown only when this machine's usage may be missing or old.
    var phoneDetail: String? {
        switch self {
        case .thisMachine, .synced: nil
        case .scanning: "Reading history"
        case .waiting: "Waiting to connect"
        case .cannotSync: "Can't sync right now"
        case .unavailable: "Not reachable"
        }
    }
}
