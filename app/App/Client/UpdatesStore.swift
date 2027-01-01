import Foundation
import Observation

/// The app release each machine runs and the harness versions on each, as Settings → Updates
/// shows them. The server runs updates; this holds their state and sends the commands.
/// Harness rows come from `MachinesStore`. The newest release is read from the app's update
/// feed, and this Mac updates itself through Sparkle; another Mac is told to update itself the
/// same way, with no window there. A Linux machine's server is updated by this Mac's server to
/// the release this Mac carries. The channels runtime comes with the app and updates with it.
@MainActor
@Observable
final class UpdatesStore {
    /// What one Update button covers.
    enum Request: Hashable, Sendable {
        /// Everything on every machine.
        case everything
        /// Woven Matter on every machine.
        case apps
        /// Every harness on every machine.
        case harnesses
        /// Everything on one machine.
        case machine(String)
        /// Woven Matter alone on one machine.
        case app(machineID: String)
        case harness(machineID: String, harnessID: String)
    }

    /// One harness on one machine.
    struct Harness: Identifiable, Equatable, Sendable {
        let id: String
        let name: String
        /// "1.2.0 → 1.3.0", or the installed version, then whose it is: "0.9.4 · Homebrew".
        let versions: String?
        /// How to update it by hand when Woven Matter can't, or what it lacks.
        let note: String?
        let check: UpdateCheck
        let updating: Bool
        let error: String?
    }

    /// What one machine has to update.
    struct MachineState: Equatable, Sendable {
        /// A newer Woven Matter release than the one it runs is published, or another machine runs one.
        var appCheck: UpdateCheck = .notChecked
        var appUpdateAvailable: Bool { appCheck == .available }
        /// A Linux machine takes the server release this Mac carries, so this Mac updates first.
        var appWaitsForThisMac = false
        var updatingApp = false
        /// Its harnesses; nil until the machine has reported them.
        var harnesses: [Harness]?
        var harnessError: String?

        var harnessCheck: UpdateCheck = .notChecked
        var check: UpdateCheck { .summary([appCheck, harnessCheck]) }
        /// Keep the sidebar indicator during a recheck. Bulk actions still wait for the new result.
        var hasUpdate = false
        var isUpdating: Bool { updatingApp || (harnesses ?? []).contains(where: \.updating) }
    }

    /// The newest published release, once checked.
    private(set) var latestVersion: String?
    private var readingRelease = false
    var checking: Bool {
        readingRelease || machineStore?.checkingHarnesses.values.contains(where: { !$0.isEmpty }) == true
    }
    private(set) var releaseError: String?
    @ObservationIgnored private weak var machineStore: MachinesStore?

    func attach(_ machines: MachinesStore) {
        machineStore = machines
    }

    /// Per machine, by machine id: its Woven Matter, with its harnesses once read. This Mac or
    /// a Linux machine behind the newest release, or behind another machine, has an update.
    var machines: [String: MachineState] {
        var result: [String: MachineState] = [:]
        guard let store = machineStore, let thisVersion = store.thisMachine?.appVersion else { return result }
        let target = store.machines.compactMap(\.appVersion).reduce(latestVersion ?? thisVersion) {
            Self.isBehind($0, latest: $1) ? $1 : $0
        }
        for machine in store.machines {
            var state = MachineState()
            let appBehind = Self.isBehind(machine.appVersion, latest: target)
            if readingRelease { state.appCheck = .checking }
            else if appBehind { state.appCheck = .available }
            else if releaseError != nil || machine.appVersion == nil { state.appCheck = .unavailable }
            else if latestVersion != nil { state.appCheck = .current }
            if machine.isThisMachine {
                state.updatingApp = DesktopUpdater.shared.isInstalling || DesktopUpdater.shared.hasStagedUpdate
                    || DesktopUpdater.shared.isAssembling
            } else if machine.platform == .linux {
                state.appWaitsForThisMac = state.appUpdateAvailable && !Self.isBehind(machine.appVersion, latest: thisVersion)
                state.updatingApp = store.isBusy(machine.id)
            } else {
                state.updatingApp = store.isUpdatingApp(machine.id)
            }
            let unavailable = store.harnessInventoryUnavailable.contains(machine.id)
            // Pi Durable comes with Woven Matter, so it has no update of its own.
            let harnesses = store.harnesses(on: machine.id).filter {
                $0.runtimeKind != .defaultAgent && ($0.isInstalled || $0.state == .unavailable)
            }
            state.hasUpdate = appBehind || (!unavailable && harnesses.contains(where: \.updateAvailable))
            if unavailable && harnesses.isEmpty {
                state.harnessError = (machine.isThisMachine ? ClientError.notConnected : .machineNotConnected(machine.name))
                    .localizedDescription
            } else if store.runtimesRead.contains(machine.id) {
                state.harnesses = harnesses.map { harness in
                    let kind = harness.runtimeKind
                    let installed = harness.installedVersion
                    let latest = harness.components.first?.updateVersion
                    let owner: String? = switch harness.installation?.owner {
                    case .homebrew?: "Homebrew"
                    case .npm?: "npm"
                    default: kind == .defaultAgent ? "Managed by Woven Matter" : nil
                    }
                    let note = [harness.incompatible, [.manual, .unavailable].contains(harness.versionCheck) ? harness.manualUpdate : nil].compactMap { $0 }
                    return Harness(id: kind.rawValue, name: kind.displayName,
                                   versions: [latest.map { "\(installed ?? "?") → \($0)" } ?? installed, owner].compactMap { $0 }
                                       .joined(separator: " · "),
                                   note: note.isEmpty ? nil : note.joined(separator: " "),
                                   check: store.isCheckingHarness(kind, on: machine.id) ? .checking
                                       : unavailable ? .unavailable : harness.versionCheck,
                                   updating: store.operation(kind, on: machine.id) != nil,
                                   error: store.harnessError(kind, on: machine.id))
                }
            }
            state.harnessCheck = .harnesses(state.harnesses?.map(\.check),
                                             checking: store.isCheckingHarnesses(on: machine.id),
                                             checked: store.latestVersions[machine.id] != nil, unavailable: unavailable)
            result[machine.id] = state
        }
        return result
    }
    private(set) var failures: [String] = []
    /// Another machine is online but can't sync with this Mac until both run the same release.
    var cannotSync: Bool {
        machineStore?.machines.contains { $0.isOnline && !$0.syncs } ?? false
    }

    /// True when `version` is older than `latest`, comparing dotted numbers.
    static func isBehind(_ version: String?, latest: String?) -> Bool {
        guard let version, let latest else { return false }
        return version.compare(latest, options: .numeric) == .orderedAscending
    }

    init() {}

    func state(of machineID: String) -> MachineState { machines[machineID] ?? MachineState() }

    var running: Bool { machines.values.contains(where: \.isUpdating) }
    /// A Woven Matter app, Woven server or harness is updating.
    var updatingSoftware: Bool { isUpdating(.apps) || isUpdating(.harnesses) }
    /// An update the Updates page offers: Woven Matter or a harness on a machine that is online.
    var updateOffered: Bool {
        let states = machines
        return machineStore?.onlineMachines.contains { states[$0.id]?.hasUpdate == true } ?? false
    }
    /// Machines with something to update.
    var availableCount: Int {
        let states = machines
        return machineStore?.onlineMachines.filter { states[$0.id]?.hasUpdate == true }.count ?? 0
    }
    var summary: String {
        if running { return "Updating…" }
        return availableCount == 1 ? "1 machine" : "\(availableCount) machines"
    }

    func isUpdating(_ request: Request) -> Bool {
        switch request {
        case .everything: running
        case .apps: machines.values.contains(where: \.updatingApp)
        case .harnesses: machines.values.contains { ($0.harnesses ?? []).contains(where: \.updating) }
        case .machine(let id): state(of: id).isUpdating
        case .app(let id): state(of: id).updatingApp
        case .harness(let machineID, let harnessID):
            (state(of: machineID).harnesses ?? []).contains { $0.id == harnessID && $0.updating }
        }
    }

    /// The machines whose Woven Matter, or Woven server, a request updates: this Mac through
    /// Sparkle when a newer release is out, another Mac that is behind, and a Linux machine on
    /// another release than this Mac's.
    private func appTargets(_ request: Request) -> (thisMac: Machine?, otherMacs: [Machine], linuxServers: [Machine]) {
        guard let store = machineStore, let thisMac = store.thisMachine else { return (nil, [], []) }
        let thisMacBehind = Self.isBehind(thisMac.appVersion, latest: latestVersion)
        let updatesThisMac: Bool = switch request {
        case .everything, .apps: thisMacBehind
        case .machine(let id), .app(let id): id == thisMac.id && thisMacBehind
        case .harnesses, .harness: false
        }
        let servers: [Machine] = switch request {
        case .everything, .apps: store.otherMachines.filter(\.isOnline)
        case .machine(let id), .app(let id): store.otherMachines.filter { $0.id == id }
        case .harnesses, .harness: []
        }
        return (updatesThisMac ? thisMac : nil,
                servers.filter { $0.platform == .mac && $0.isOnline && state(of: $0.id).appUpdateAvailable },
                servers.filter { $0.platform == .linux && $0.appVersion != nil && $0.appVersion != thisMac.appVersion })
    }

    /// Whether a request may start: it waits while everything it covers is already updating.
    func canStart(_ request: Request) -> Bool {
        !isUpdating(request)
    }

    /// Outside Updates, read the app release and any missing inventory.
    func loadIfNeeded() {
        if latestVersion == nil { checkRelease() }
        guard let store = machineStore else { return }
        for machine in store.onlineMachines where !store.runtimesRead.contains(machine.id) { store.refreshHarnesses(on: machine.id) }
    }

    func checkRelease() {
        guard !readingRelease else { return }
        readingRelease = true
        Task {
            defer { readingRelease = false }
            do {
                latestVersion = try await Self.newestRelease()
                releaseError = nil
            } catch {
                releaseError = error.localizedDescription
            }
        }
    }

    /// Each machine checks independently, so a slow host cannot delay the others.
    func checkAll() {
        guard let store = machineStore, store.thisMachine != nil else {
            failures = [ClientError.notConnected.localizedDescription]
            return
        }
        failures = []
        checkRelease()
        for machine in store.onlineMachines {
            Task { await store.checkAllHarnesses(on: machine.id) }
        }
    }

    /// The newest `sparkle:shortVersionString` in the feed this app updates from.
    static func newestRelease() async throws -> String {
        guard let feed = (Bundle.main.object(forInfoDictionaryKey: "SUFeedURL") as? String).flatMap(URL.init(string:)) else {
            throw URLError(.badURL)
        }
        let request = URLRequest(url: feed, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
        let (data, response) = try await URLSession.shared.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
        let reader = AppcastVersions()
        let parser = XMLParser(data: data)
        parser.delegate = reader
        guard parser.parse(), let newest = reader.versions.max(by: { isBehind($0, latest: $1) }) else {
            throw URLError(.cannotParseResponse)
        }
        return newest
    }

    /// Runs the updates a request covers: this Mac's Woven Matter through Sparkle, which
    /// restarts the app and with it the server; another Mac's, behind, which that Mac installs
    /// itself; a Linux machine's server, on another release than this Mac's, through this Mac's
    /// server; and each machine's harnesses.
    func start(_ request: Request) {
        guard let store = machineStore, store.thisMachine != nil else {
            failures = [ClientError.notConnected.localizedDescription]
            return
        }
        failures = []
        func outdated(_ machineID: String) -> [AgentRuntimeKind] {
            (state(of: machineID).harnesses ?? []).compactMap {
                $0.check == .available ? AgentRuntimeKind(rawValue: $0.id) : nil
            }
        }
        var harnesses: [(machineID: String, kind: AgentRuntimeKind)] = []
        switch request {
        case .everything, .harnesses:
            for machine in store.onlineMachines { harnesses += outdated(machine.id).map { (machine.id, $0) } }
        case .machine(let id): harnesses = outdated(id).map { (id, $0) }
        case .harness(let machineID, let harnessID):
            harnesses = AgentRuntimeKind.allCases.filter { $0.rawValue == harnessID }.map { (machineID, $0) }
        case .apps, .app: break
        }
        let (updatesThisApp, otherMacs, linuxServers) = appTargets(request)
        if updatesThisApp != nil, let failure = DesktopUpdater.shared.installUpdate() { failures.append(failure) }
        for machine in otherMacs {
            Task { if let failure = await store.sendUpdateApp(machine.id) { failures.append(failure) } }
        }
        for machine in linuxServers {
            Task { if let failure = await store.sendUpdateServer(machine.id) { failures.append(failure) } }
        }
        for (machineID, kind) in harnesses { store.update(kind, on: machineID) }
    }
}

/// Reads every release version an appcast lists.
private final class AppcastVersions: NSObject, XMLParserDelegate {
    private(set) var versions: [String] = []
    private var text: String?

    func parser(_ parser: XMLParser, didStartElement element: String, namespaceURI: String?, qualifiedName: String?,
                attributes: [String: String] = [:]) {
        if element == "sparkle:shortVersionString" { text = "" }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) { text? += string }

    func parser(_ parser: XMLParser, didEndElement element: String, namespaceURI: String?, qualifiedName: String?) {
        guard element == "sparkle:shortVersionString", let value = text?.trimmingCharacters(in: .whitespacesAndNewlines) else { return }
        if !value.isEmpty { versions.append(value) }
        text = nil
    }
}
