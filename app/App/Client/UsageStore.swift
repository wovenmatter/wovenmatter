import Foundation
import Observation
import WovenProtocol

/// Usage records, analytics, provider limits, per-machine usage and the price table.
/// This Mac's server sums every machine's synced records, which cover every harness on
/// that machine, inside Woven Matter or not. Limits are read from every machine this Mac
/// reaches, and an account signed in on several of them is one account.
/// On an iPhone or iPad the device's core sums the same synced records. The UI
/// asks connected machines for their limits and one online machine for prices.
@MainActor
@Observable
final class UsageStore {
    /// Synced records for the selected range and live limits load independently.
    private(set) var analytics: UsageAnalyticsSnapshot?
    private(set) var limits: UsageLimitsSnapshot?
    /// The last failure to read usage or limits.
    private(set) var error: String?
    private(set) var isRefreshing = false
    private(set) var isRefreshingLimits = false
    /// Every machine whose usage the pages include, this machine first.
    private(set) var machines: [UsageMachineSummary] = []
    private(set) var prices = UsagePriceState()
    @ObservationIgnored private weak var server: ServerConnection?
    @ObservationIgnored private weak var machineStore: MachinesStore?
    @ObservationIgnored private weak var deviceStore: DevicesStore?
    /// Usage reads started, so a reply can tell whether a later one began.
    @ObservationIgnored private var refreshes = 0
    /// The refresh the refreshing flags belong to.
    @ObservationIgnored private var flagsOwner = 0
    /// A later request or a change of machines supersedes an earlier read.
    @ObservationIgnored private var limitRequests = 0
    #if os(macOS)
    /// A refresh took on reading limits and has not finished it.
    @ObservationIgnored private var limitsOwed = false
    #else
    @ObservationIgnored private var limitSources: [String: String] = [:]
    @ObservationIgnored private var limitsReadAt = Date.distantPast
    #endif
    /// The range the page last asked for; nil until it first did.
    @ObservationIgnored private var lastRange: UsageTimeRange?
    @ObservationIgnored private var automatic: Task<Void, Never>?
    @ObservationIgnored private var lastAutomatic = Date.distantPast

    init() {}

    func attach(_ server: ServerConnection, machines: MachinesStore, devices: DevicesStore) {
        self.server = server
        machineStore = machines
        deviceStore = devices
    }

    /// Re-reads usage for the range, and provider limits when asked. Only the
    /// most recent read sets the usage it reads and the error, so a slow reply
    /// for a range no longer selected changes nothing; the refreshing flags
    /// belong to the most recent refresh the page asked for, which clears
    /// them however it ends. The usage is shown as soon as it arrives.
    func refresh(range: UsageTimeRange, refreshLimits: Bool = false) async {
        lastRange = range
        refreshes += 1
        let generation = refreshes
        flagsOwner = generation
        #if os(macOS)
        // Limits are read when asked for, when they never have been, and when
        // an earlier refresh still owed them: this call takes that read over
        // from the start, so an older call's reply can no longer apply.
        var limitsOwner: Int?
        if refreshLimits || limitsOwed || limits == nil {
            limitsOwed = true
            limitRequests += 1
            limitsOwner = limitRequests
        }
        isRefreshingLimits = limitsOwner != nil
        #endif
        isRefreshing = true
        defer {
            if flagsOwner == generation {
                isRefreshing = false
                #if os(macOS)
                isRefreshingLimits = false
                #endif
            }
        }
        guard let server, server.isConnected else {
            error = ClientError.notConnected.localizedDescription
            return
        }
        await read(range: range, generation: generation, from: server)
        #if os(macOS)
        // Only the latest refresh the page asked for reads limits.
        guard let limitsOwner, limitsOwner == limitRequests, flagsOwner == generation else { return }
        do {
            let result = try await readLimits(on: machineStore?.machines ?? [], local: server)
            guard limitsOwner == limitRequests else { return }
            limits = result
            limitsOwed = false
        } catch {
            guard limitsOwner == limitRequests else { return }
            limitsOwed = false
            self.error = error.localizedDescription
        }
        #endif
    }

    /// The library's usage changed: the page re-reads the range it last
    /// showed, at most once every few seconds and without its refreshing
    /// spinner, once it has been read in this run.
    func usageChanged() {
        guard lastRange != nil, automatic == nil else { return }
        let wait = max(0, Self.automaticInterval - Date().timeIntervalSince(lastAutomatic))
        automatic = Task { [weak self] in
            try? await Task.sleep(for: .seconds(wait))
            guard let self else { return }
            self.automatic = nil
            self.lastAutomatic = Date()
            guard let range = self.lastRange, let server = self.server, server.isConnected else { return }
            self.refreshes += 1
            await self.read(range: range, generation: self.refreshes, from: server, reportsErrors: false)
        }
    }

    private static let automaticInterval: TimeInterval = 5

    #if os(iOS)
    /// Start reads only while Limits is visible. Switching away and back can
    /// reuse a pending read or a recent answer from the same online machines.
    func refreshDeviceLimits(on machines: [Machine], visible: Bool, force: Bool = false) async {
        let online = machines.filter(\.isOnline)
        let sources = Dictionary(uniqueKeysWithValues: online.map { ($0.id, $0.name) })
        if sources != limitSources {
            limitSources = sources
            limitRequests += 1
            isRefreshingLimits = false
            limits = nil
        }
        guard visible, !online.isEmpty, !isRefreshingLimits else { return }
        guard force || limits == nil || Date().timeIntervalSince(limitsReadAt) >= 60 else { return }
        let request = limitRequests
        isRefreshingLimits = true
        // Only the Mac's own server can throw. An unreachable remote is named.
        let result = try? await readLimits(on: online)
        guard request == limitRequests else { return }
        limits = result
        limitsReadAt = result?.unreached.count == online.count ? .distantPast : Date()
        isRefreshingLimits = false
    }
    #endif

    /// The server the price table is read from: this Mac's. A device's core
    /// does not download it, so there it is any online machine's.
    private var pricesServer: ServerConnection? {
        #if os(macOS)
        return server
        #else
        guard let machineStore else { return nil }
        return machineStore.machines.lazy.compactMap { machineStore.connection(for: $0.id) }.first
        #endif
    }

    /// Reads usage for the range and shows it, unless a later read began.
    /// Only a read the page asked for sets or clears the error; an automatic
    /// one leaves it as it is, and on failure changes nothing.
    private func read(range: UsageTimeRange, generation: Int, from server: ServerConnection, reportsErrors: Bool = true) async {
        let now = Date()
        let interval = range.interval(relativeTo: now)
        do {
            // A range up to now takes in this second; one that ends at a
            // fixed time (Yesterday) ends there, as the server's end does.
            let end = range == .yesterday ? interval.end : interval.end.addingTimeInterval(1)
            let report = try await server.call(ReadUsage(start: interval.start, end: end,
                                                         periodSeconds: range.usesHourlyBuckets ? 3600 : 86_400,
                                                         timeZone: TimeZone.current.identifier))
            guard generation == refreshes else { return }
            let names = Dictionary((machineStore?.machines ?? []).map { ($0.id, $0.name) }
                                   + (deviceStore?.devices ?? []).map { ($0.device.id, $0.device.name) },
                                   uniquingKeysWith: { first, _ in first })
            let deviceIDs = Set((deviceStore?.devices ?? []).map(\.device.id))
            let samples = report.groups.enumerated().map { Self.sample($1, index: $0, onDevice: deviceIDs.contains($1.machineID)) }
            let sources = Dictionary(grouping: samples, by: \.machineID).map { machineID, values in
                UsageSourceCoverage(id: machineID, sourceName: names[machineID] ?? "Removed machine", provider: .unknown, harness: nil,
                                    status: .available, location: "Woven library",
                                    discoveredSessions: Set(values.map(\.sessionID)).count, attributedSamples: values.count, detail: "")
            }.sorted { $0.sourceName < $1.sourceName }
            analytics = UsageAnalyticsSnapshot(range: range, generatedAt: now, samples: samples, sources: sources)
            machines = summaries(report)
            if reportsErrors { error = nil }
        } catch {
            guard reportsErrors, generation == refreshes else { return }
            self.error = error.localizedDescription
        }
    }

    /// Loads the API list-price table, again when `force` is set.
    func loadPrices(force: Bool = false) async {
        guard force || (prices.table == nil && !prices.isLoading) else { return }
        guard let server = pricesServer, server.isConnected else {
            prices.error = ClientError.notConnected.localizedDescription
            return
        }
        prices.isLoading = true
        defer { prices.isLoading = false }
        do {
            let table = try await server.call(ReadModelPrices(refresh: force))
            prices.table = UsageRateTable(rates: table.prices.mapValues {
                UsageTokenRate(input: $0.input, output: $0.output, cacheRead: $0.cacheRead, cacheWrite: $0.cacheWrite)
            })
            prices.fetchedAt = table.fetchedAt
            prices.error = nil
        } catch {
            prices.error = error.localizedDescription
        }
    }

    // MARK: Mapping

    /// Each machine, this Mac first, then each iPhone and iPad, whose usage
    /// arrives when it syncs.
    private func summaries(_ report: UsageReport) -> [UsageMachineSummary] {
        let all = machineStore?.machines ?? []
        let devices = (deviceStore?.devices ?? []).map { status in
            UsageMachineSummary(id: status.device.id, name: status.device.name,
                                state: status.lastSyncedAt == nil && report.newestByMachine[status.device.id] == nil ? .waiting : .synced,
                                syncedAt: report.newestByMachine[status.device.id], detail: nil)
        }
        return all.map { machine in
            let state: UsageMachineSyncState = if machine.isThisMachine { .thisMachine }
                else if machine.isOnline && !machine.syncs { .cannotSync }
                else if machine.isOnline { .synced }
                else if report.newestByMachine[machine.id] == nil { .waiting }
                else { .unavailable }
            return UsageMachineSummary(id: machine.id, name: machine.name, state: state,
                                       syncedAt: report.newestByMachine[machine.id], detail: nil)
        } + devices
    }

    /// One group of usage. Pi Durable on an iPhone or iPad is its Quick Chat.
    private static func sample(_ group: UsageGroup, index: Int, onDevice: Bool) -> UsageSample {
        let provider = provider(runtime: group.runtime, model: group.model)
        let bare = group.model.split(separator: "/").last.map(String.init) ?? group.model
        let family = bare.replacingOccurrences(of: #"-\d{8}$"#, with: "", options: .regularExpression)
        let harness = group.runtime == .piCLI ? "Pi CLI"
            : onDevice && group.runtime == .piDurable ? "Quick Chat"
            : AgentRuntimeKind(runtime: group.runtime)?.displayName ?? group.runtime.rawValue
        // Usage outside Woven Matter has the harness's own session.
        let session = group.sessionID ?? group.nativeSessionID.map { "\(group.runtime.rawValue):\($0)" } ?? ""
        return UsageSample(
            id: "\(group.machineID):\(index)", provider: provider, timestamp: group.latest,
            sessionID: session, model: group.model, canonicalModel: bare,
            modelFamily: family.isEmpty ? "Unknown" : family, billingProvider: provider.displayName,
            billingRoute: provider.displayName, reasoningLevel: nil, harness: harness,
            application: group.inWoven ? "Woven Matter" : harness, agent: nil, workspace: nil,
            tokens: UsageTokenCounts(inputTokens: group.amounts.input, cachedInputTokens: group.amounts.cacheRead,
                                     cacheCreationTokens: group.amounts.cacheWrite, outputTokens: group.amounts.output),
            requestCount: group.amounts.requests, costUSD: group.amounts.cost > 0 ? group.amounts.cost : nil,
            sourceID: group.machineID, machineID: group.machineID)
    }

    /// Who bills the usage: the harness's own provider, or the provider a
    /// Pi Durable or OpenCode model names first ("openrouter/…").
    private static func provider(runtime: RuntimeKind, model: String) -> ProviderKind {
        switch runtime {
        case .codex: return .codex
        case .claudeCode: return .claude
        case .grokBuild: return .grok
        default: break
        }
        let prefix = model.split(separator: "/").first.map { $0.lowercased() } ?? ""
        switch prefix {
        case "openai", "openai-codex": return .codex
        case "anthropic", "claude": return .claude
        case "xai", "grok": return .grok
        case "openrouter": return .openRouter
        case "opencode-go", "opencode": return .openCodeGo
        default:
            let lower = model.lowercased()
            if lower.hasPrefix("gpt") || lower.hasPrefix("o3") || lower.hasPrefix("o4") { return .codex }
            if lower.hasPrefix("claude") { return .claude }
            if lower.hasPrefix("grok") { return .grok }
            return .unknown
        }
    }

    /// Ask each machine once. Only a Mac includes its own server. A device's
    /// in-app core has no limits route and never receives a request.
    private func readLimits(on machines: [Machine], local: ServerConnection? = nil) async throws -> UsageLimitsSnapshot {
        let thisID = machines.first(where: \.isThisMachine)?.id ?? ""
        let names = Dictionary(machines.map { ($0.id, $0.name) }, uniquingKeysWith: { first, _ in first })
        let others = machines.filter { !$0.isThisMachine }
        var targets: [(id: String, connection: ServerConnection?)] = []
        if let local { targets.append((thisID, local)) }
        targets += others.map { ($0.id, machineStore?.connection(for: $0.id)) }
        // Every machine is asked at once; each answers in its own time.
        let asks = targets.map { target in
            (target.id, Task { () -> Result<[UsageLimit], any Error>? in
                guard let connection = target.connection else { return nil }
                // Give remote machines longer than the server's provider checks,
                // but don't let one stalled reply block all the other readings.
                let timeout: Duration? = target.id == thisID ? nil : .seconds(45)
                do { return .success(try await connection.call(ReadUsageLimits(), timeout: timeout)) }
                catch { return .failure(error) }
            })
        }
        var read: [String: Result<[UsageLimit], any Error>] = [:]
        for (id, ask) in asks { read[id] = await ask.value }
        if case .failure(let error)? = read[thisID] { throw error }
        let readings = targets.compactMap { target in
            (try? read[target.id]?.get()).map { (machineID: target.id, limits: $0) }
        }
        let unreached = others.filter { (try? read[$0.id]?.get()) == nil }.map(\.name)
        let accounts = UsageLimit.merged(readings).compactMap { Self.account($0, names: names) }
        return UsageLimitsSnapshot(accounts: accounts, unreached: unreached)
    }

    private static func account(_ merged: UsageLimit.Merged, names: [String: String]) -> UsageLimitAccount? {
        let limit = merged.limit
        // A provider a newer machine reads and this release does not know is left out.
        guard let provider = ProviderKind(rawValue: limit.provider), provider != .unknown else { return nil }
        let windows = limit.windows.map { window in
            ProviderQuotaWindow(id: window.id, label: window.label, remainingPercent: max(0, 100 - window.usedPercent),
                                usageKnown: true, windowMinutes: window.windowMinutes, resetsAt: window.resetsAt,
                                resetDescription: nil)
        }
        let budget: ProviderReportedBudget? = limit.cap.map { cap in
            ProviderReportedBudget(usedMicros: micros(cap.limit - cap.remaining), limitMicros: micros(cap.limit),
                                   remainingMicros: micros(cap.remaining),
                                   usedPercent: min(100, max(0, (cap.limit - cap.remaining) / cap.limit * 100)),
                                   currency: "USD", period: (cap.period.map { $0 + " " } ?? "") + "key limit")
        }
        let spending = limit.spending.map { spend in
            ProviderUsageDetail(id: spend.label, label: spend.label,
                                value: spend.dollars > 0 && spend.dollars < 0.01
                                    ? "Under $0.01" : UsageFormat.money(micros(spend.dollars), currency: "USD"))
        }
        let machines = merged.machineIDs.map { names[$0] ?? "Removed machine" }
        let scope = limit.account.isEmpty ? "\(merged.machineIDs.first ?? ""):\(limit.accountLabel)" : limit.account
        return UsageLimitAccount(provider: provider, accountScopeID: scope, accountLabel: limit.accountLabel, plan: limit.plan,
                                 machines: machines, status: limit.error == nil ? .available : .failed, quotaWindows: windows,
                                 providerBudget: budget, details: spending, source: machines.joined(separator: ", "), detail: limit.error ?? "",
                                 refreshError: limit.error, dashboardURL: provider.usageDashboardURL)
    }

    private static func micros(_ dollars: Double) -> Int64 { Int64((dollars * 1_000_000).rounded()) }
}
