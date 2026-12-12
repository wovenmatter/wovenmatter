import Foundation
import Observation
import WovenProtocol

/// The app release each machine runs and the harness versions on each, as Settings → Updates
/// shows them. The server runs updates; this holds their state and sends the commands.
/// Harness rows come from `MachinesStore`. The newest release is read from the app's update
/// feed, and this Mac updates itself through Sparkle; another Mac is told to update itself the
/// same way, with no window there. A Linux machine's server is updated by this Mac's server to
/// the release this Mac carries. The bots runtime comes with the app; the bots' containers are
/// updated by that runtime, on the one machine they run on.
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
        /// The bots, on the machine they run on.
        case bots(machineID: String)
    }

    /// One harness on one machine.
    struct Harness: Identifiable, Equatable, Sendable {
        let id: String
        let name: String
        /// "1.2.0 → 1.3.0", or the installed version.
        let versions: String?
        let updateAvailable: Bool
        let checking: Bool
        let updating: Bool
        let error: String?
    }

    /// What one machine has to update.
    struct MachineState: Equatable, Sendable {
        /// A newer Woven Matter release than the one it runs is published, or another machine runs one.
        var appUpdateAvailable = false
        /// A Linux machine takes the server release this Mac carries, so this Mac updates first.
        var appWaitsForThisMac = false
        var updatingApp = false
        /// Its harnesses; nil until the machine has reported them.
        var harnesses: [Harness]?
        var harnessError: String?
        /// The bots run here, are reachable, and an update would change some of them.
        var botsUpdateAvailable = false
        var updatingBots = false

        var hasUpdate: Bool { appUpdateAvailable || botsUpdateAvailable || (harnesses ?? []).contains(where: \.updateAvailable) }
        var isUpdating: Bool { updatingApp || updatingBots || (harnesses ?? []).contains(where: \.updating) }
    }

    /// The newest published release, once checked.
    private(set) var latestVersion: String?
    private(set) var checking = false
    private(set) var checkedAt: Date?
    private(set) var releaseError: String?
    @ObservationIgnored private weak var machineStore: MachinesStore?
    @ObservationIgnored private weak var botsStore: BotsStore?

    func attach(_ machines: MachinesStore, bots: BotsStore) {
        machineStore = machines
        botsStore = bots
        DesktopUpdater.shared.onInstall = { [weak self] release in
            guard let self, let continuation = linuxAfterRelaunch else { return }
            linuxAfterRelaunch = nil
            guard continuation.release == release else { return }
            UserDefaults.standard.set(try? JSONEncoder().encode(continuation), forKey: Self.pendingKey)
        }
        DesktopUpdater.shared.onAbort = { [weak self] in
            self?.linuxAfterRelaunch = nil
            UserDefaults.standard.removeObject(forKey: Self.pendingKey)
        }
        resumeLinuxUpdates(machines)
    }

    /// The machine the bots run on, while its bots runtime is reached.
    private var botsHost: String? { botsStore.flatMap { $0.isConnected ? $0.hostMachineID : nil } }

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
            state.appUpdateAvailable = Self.isBehind(machine.appVersion, latest: target)
            if machine.isThisMachine {
                state.updatingApp = DesktopUpdater.shared.isInstalling || DesktopUpdater.shared.hasStagedUpdate
                    || DesktopUpdater.shared.isAssembling
            } else if machine.platform == .linux {
                state.appWaitsForThisMac = state.appUpdateAvailable && !Self.isBehind(machine.appVersion, latest: thisVersion)
                state.updatingApp = store.isBusy(machine.id)
            } else {
                state.updatingApp = store.isUpdatingApp(machine.id)
            }
            if store.harnessInventoryUnavailable.contains(machine.id) && store.harnesses(on: machine.id).isEmpty {
                state.harnessError = (machine.isThisMachine ? ClientError.notConnected : .machineNotConnected(machine.name))
                    .localizedDescription
            } else if store.runtimesRead.contains(machine.id) {
                state.harnesses = store.harnesses(on: machine.id).filter(\.isInstalled).map { harness in
                    let kind = harness.runtimeKind
                    let installed = harness.installedVersion
                    let latest = harness.components.first?.updateVersion
                    return Harness(id: kind.rawValue, name: kind.displayName,
                                   versions: latest.map { "\(installed ?? "?") → \($0)" } ?? installed,
                                   updateAvailable: harness.updateAvailable,
                                   checking: store.isCheckingHarness(kind, on: machine.id),
                                   updating: store.operation(kind, on: machine.id) != nil,
                                   error: store.harnessError(kind, on: machine.id))
                }
            }
            if machine.id == botsHost, let bots = botsStore {
                state.botsUpdateAvailable = (bots.botsToUpdate ?? 0) > 0
                state.updatingBots = bots.updating
            }
            result[machine.id] = state
        }
        return result
    }
    private(set) var failures: [String] = []
    private var batch: Request?
    private var linuxAfterRelaunch: LinuxUpdates?
    private static let pendingKey = "updates.linuxAfterRelaunch"
    private struct LinuxUpdates: Codable {
        let release: String
        let devices: [String]
        let requested: Date
    }

    /// Update All must send the Linux payload from the newly installed Mac.
    /// Consume the request once, only on the intended release and only for
    /// the device IDs selected before relaunch. Never schedule a later retry.
    private func resumeLinuxUpdates(_ store: MachinesStore) {
        guard let data = UserDefaults.standard.data(forKey: Self.pendingKey) else { return }
        UserDefaults.standard.removeObject(forKey: Self.pendingKey)
        guard let pending = try? JSONDecoder().decode(LinuxUpdates.self, from: data),
              pending.release == AppRelease.running.version,
              (0...3600).contains(Date().timeIntervalSince(pending.requested)) else {
            failures.append("The Mac update did not finish as expected. Check Updates before updating Linux devices.")
            return
        }
        batch = .apps
        Task {
            defer { batch = nil }
            let deadline = ContinuousClock.now + .seconds(90)
            for id in pending.devices {
                while (store.connection(for: id) == nil || store.machine(id: id) == nil), ContinuousClock.now < deadline {
                    try? await Task.sleep(for: .seconds(1))
                }
                guard let device = store.machine(id: id), device.platform == .linux,
                      let release = store.connection(for: id)?.remote?.appVersion else {
                    failures.append("Could not reconnect to \(store.machine(id: id)?.name ?? "a Linux device"). Check Updates on this Mac.")
                    continue
                }
                if Self.isBehind(release, latest: pending.release), let failure = await store.sendUpdateServer(id) {
                    failures.append(failure)
                }
            }
        }
    }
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

    var running: Bool { batch != nil || machines.values.contains(where: \.isUpdating) }
    /// A Woven Matter app, Woven server or harness is updating; a bots update syncs nothing.
    var updatingSoftware: Bool { isUpdating(.apps) || isUpdating(.harnesses) }
    /// Some machine has something to update.
    var anyUpdate: Bool { machines.values.contains(where: \.hasUpdate) }
    /// An update the Updates page offers: Woven Matter, a harness or the bots on a machine
    /// that is online.
    var updateOffered: Bool {
        let states = machines
        return machineStore?.onlineMachines.contains { states[$0.id]?.hasUpdate == true } ?? false
    }
    /// Machines with something to update.
    var availableCount: Int { machines.values.filter(\.hasUpdate).count }
    var summary: String {
        if running { return "Updating…" }
        return availableCount == 1 ? "1 machine" : "\(availableCount) machines"
    }

    func isUpdating(_ request: Request) -> Bool {
        if batch == request { return true }
        return switch request {
        case .everything: running
        case .apps: machines.values.contains(where: \.updatingApp)
        case .harnesses: machines.values.contains { ($0.harnesses ?? []).contains(where: \.updating) }
        case .machine(let id): state(of: id).isUpdating
        case .app(let id): state(of: id).updatingApp
        case .harness(let machineID, let harnessID):
            (state(of: machineID).harnesses ?? []).contains { $0.id == harnessID && $0.updating }
        case .bots(let id): state(of: id).updatingBots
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
        case .harnesses, .harness, .bots: false
        }
        let servers: [Machine] = switch request {
        case .everything, .apps: store.otherMachines
        case .machine(let id), .app(let id): store.otherMachines.filter { $0.id == id }
        case .harnesses, .harness, .bots: []
        }
        // Allow an explicit repair of a stopped Linux server over SSH.
        // Bulk updates still include only machines known to be online.
        let repair: Bool = if case .app = request { true } else { false }
        return (updatesThisMac ? thisMac : nil,
                servers.filter { $0.platform == .mac && $0.isOnline && state(of: $0.id).appUpdateAvailable },
                servers.filter { $0.platform == .linux && ($0.isOnline || repair) &&
                    Self.isBehind($0.appVersion, latest: updatesThisMac ? latestVersion : thisMac.appVersion) })
    }

    /// Whether a request updates Woven Matter, or the Woven server, on `machineID`.
    private func updatesApp(_ request: Request, on machineID: String) -> Bool {
        let targets = appTargets(request)
        return ([targets.thisMac].compactMap { $0 } + targets.otherMacs + targets.linuxServers).contains { $0.id == machineID }
    }

    /// Whether a request updates the bots now. Restarting their machine would cut their update
    /// off, so a request that also updates that machine's Woven Matter leaves them for after it.
    func includesBots(_ request: Request) -> Bool {
        guard let host = botsHost else { return false }
        let covers = switch request {
        case .everything: true
        case .machine(let id), .bots(let id): id == host
        case .apps, .app, .harnesses, .harness: false
        }
        let state = state(of: host)
        guard covers, state.botsUpdateAvailable, !state.updatingBots, !state.updatingApp else { return false }
        if case .bots = request { return true }
        return !updatesApp(request, on: host)
    }

    /// Whether a request may start: it waits while everything it covers is already updating,
    /// and the bots and their machine's Woven Matter never update at once.
    func canStart(_ request: Request) -> Bool {
        guard !running else { return false }
        guard let host = botsHost else { return true }
        if case .bots = request { return !state(of: host).updatingApp }
        return !(updatesApp(request, on: host) && state(of: host).updatingBots)
    }

    /// Reads the newest release once, and this Mac's harnesses when they have not been read.
    func loadIfNeeded() {
        if latestVersion == nil, !checking, !readingRelease {
            readingRelease = true
            Task {
                latestVersion = try? await Self.newestRelease()
                readingRelease = false
            }
        }
        guard let store = machineStore else { return }
        for machine in store.onlineMachines where !store.runtimesRead.contains(machine.id) { store.refreshHarnesses(on: machine.id) }
    }
    @ObservationIgnored private var readingRelease = false

    /// Checks the update feed for the newest release and each online machine's harnesses for newer ones.
    func checkAll() async {
        guard let store = machineStore, store.thisMachine != nil else {
            failures = [ClientError.notConnected.localizedDescription]
            return
        }
        checking = true
        failures = []
        async let release = Self.newestRelease()
        for machine in store.onlineMachines { await store.checkAllHarnesses(on: machine.id) }
        await botsStore?.refreshUpdateStatus()
        do {
            latestVersion = try await release
            releaseError = nil
        } catch {
            releaseError = error.localizedDescription
        }
        checkedAt = Date()
        checking = false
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
    /// server; each machine's harnesses; and the bots, unless their machine's Woven Matter
    /// updates too. Settings asks first when the bots have work an update would stop.
    func start(_ request: Request) {
        guard let store = machineStore, store.thisMachine != nil else {
            failures = [ClientError.notConnected.localizedDescription]
            return
        }
        guard canStart(request) else { return }
        failures = []
        func outdated(_ machineID: String) -> [AgentRuntimeKind] {
            store.harnesses(on: machineID).filter(\.updateAvailable).map(\.runtimeKind)
        }
        var harnesses: [(machineID: String, kind: AgentRuntimeKind)] = []
        switch request {
        case .everything, .harnesses:
            for machine in store.onlineMachines { harnesses += outdated(machine.id).map { (machine.id, $0) } }
        case .machine(let id): harnesses = outdated(id).map { (id, $0) }
        case .harness(let machineID, let harnessID):
            harnesses = AgentRuntimeKind.allCases.filter { $0.rawValue == harnessID }.map { (machineID, $0) }
        case .apps, .app, .bots: break
        }
        let (updatesThisApp, otherMacs, linuxServers) = appTargets(request)
        let updateBots = includesBots(request)
        batch = request
        Task {
            defer { batch = nil }
            // Finish work that uses this server before Sparkle can take it down.
            for (id, kind) in harnesses {
                await store.maintain(kind, .update, on: id)
                if let error = store.harnessError(kind, on: id) { failures.append(error) }
            }
            if updateBots { await botsStore?.updateBots() }
            let remoteUpdates = otherMacs.map { machine in
                Task { @MainActor [latestVersion] in
                    await store.sendUpdateApp(machine.id, expectedVersion: latestVersion)
                }
            }
            for update in remoteUpdates {
                if let failure = await update.value { failures.append(failure) }
            }
            guard updatesThisApp != nil else {
                for machine in linuxServers {
                    if let failure = await store.sendUpdateServer(machine.id) { failures.append(failure) }
                }
                return
            }
            // Leave failures visible for retry rather than quitting underneath them.
            guard failures.isEmpty else { return }
            do {
                guard let prepare = DesktopUpdater.shared.prepareForUpdate else { throw ClientError.notConnected }
                try await prepare(false, false)
            } catch let error as ProtocolError where error.code == .busy {
                // Download while the work finishes. Sparkle checks again before installation.
            } catch {
                failures.append((error as? ProtocolError)?.message ?? error.localizedDescription)
                return
            }
            if let release = latestVersion, !linuxServers.isEmpty {
                linuxAfterRelaunch = LinuxUpdates(release: release, devices: linuxServers.map(\.id), requested: Date())
            }
            if let failure = DesktopUpdater.shared.installUpdate() {
                linuxAfterRelaunch = nil
                failures.append(failure)
            }
        }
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
