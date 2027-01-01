import Foundation
import Observation
import WovenProtocol

/// A machine whose server is replaced, or connects again, between what it said of its harnesses and what is asked of it.
@main
@MainActor
struct HarnessReconnectTests {
    static func main() async {
        await theNextServerIsAskedForNothingTheLastOneOffered()
        await anAnswerOfTheLastServerIsNotTheNextOnes()
        await aLostReadSaysNothingOfTheNewConnection()
        await anUpdateThatOutlivesItsConnectionChangesNothingShown()
        print("Harness reconnect tests passed.")
    }

    /// One of an earlier release would take either request as an update of whatever is there.
    static func theNextServerIsAskedForNothingTheLastOneOffered() async {
        for operation in [HarnessOperation.update, .install] {
            let (store, server) = await machine()
            server.answer = { _ in [codex(installed: operation == .update)] }
            await store.checkAllHarnesses(on: "there")
            // It changes places without the store having had a chance to look.
            server.answer = { _ in [codex(installed: true, follows: false)] }
            server.disconnect()
            server.connect()
            await store.maintain(.codex, operation, on: "there")
            precondition(server.installs.isEmpty && store.harnessError(.codex, on: "there") == HarnessInstallation.updateWovenFirst(.codex))
            await settle()
            precondition(server.installs.isEmpty && store.harness(.codex, on: "there")?.needsWovenUpdate == true)
        }
        // A server that says it can is asked, once what it has was checked over this connection.
        let (store, server) = await machine()
        server.answer = { _ in [codex(installed: true)] }
        await store.checkAllHarnesses(on: "there")
        server.disconnect()
        await store.maintain(.codex, .update, on: "there")
        server.connect()
        await store.maintain(.codex, .update, on: "there")
        precondition(server.installs.isEmpty && store.harness(.codex, on: "there")?.versionCheck == .notChecked)
        await settle()
        await store.checkAllHarnesses(on: "there")
        await store.maintain(.codex, .update, on: "there")
        precondition(server.installs.map(\.intent) == [.update])
    }

    static func anAnswerOfTheLastServerIsNotTheNextOnes() async {
        let (store, server) = await machine()
        await settle()
        let old = Gate(), before = server.lists
        server.answer = { _ in
            await old.wait()
            return [codex(installed: true)]
        }
        let check = Task { await store.checkAllHarnesses(on: "there") }
        await until { server.lists == before + 1 }
        server.disconnect()
        server.answer = { _ in [codex(installed: true, follows: false)] }
        server.connect()
        let asked = Task { await store.maintain(.codex, .update, on: "there") }
        await settle()
        old.open()
        await check.value
        await asked.value
        await settle()
        precondition(server.installs.isEmpty && server.lists > before + 1)
        precondition(store.machineRuntimes["there"]?.map(\.followsIntent) == [nil] && store.latestVersions["there"] == nil)
        precondition(!store.harnessInventoryUnavailable.contains("there"))
    }

    static func aLostReadSaysNothingOfTheNewConnection() async {
        let (store, server) = await machine()
        await settle()
        let old = Gate(), before = server.lists
        server.answer = { _ in
            await old.wait()
            throw ClientError.notConnected
        }
        let read = Task { await store.readRuntimes(on: "there", checkForUpdates: false) }
        await until { server.lists == before + 1 }
        server.disconnect()
        server.answer = { _ in [codex(installed: true)] }
        server.connect()
        old.open()
        await read.value
        precondition(!store.harnessInventoryUnavailable.contains("there"))
        await settle()
        precondition(store.harness(.codex, on: "there")?.isInstalled == true && !store.harnessInventoryUnavailable.contains("there"))
    }

    static func anUpdateThatOutlivesItsConnectionChangesNothingShown() async {
        let (store, server) = await machine()
        server.answer = { _ in [codex(installed: true)] }
        await store.checkAllHarnesses(on: "there")
        let old = Gate()
        server.installed = {
            await old.wait()
            return codex(installed: true, version: "9.0")
        }
        let update = Task { await store.maintain(.codex, .update, on: "there") }
        await until { !server.installs.isEmpty }
        server.disconnect()
        server.answer = { _ in [codex(installed: true, follows: false)] }
        server.connect()
        await settle()
        old.open()
        await update.value
        precondition(store.machineRuntimes["there"]?.map(\.version) == ["1.0"] && !store.isMaintaining(.codex, on: "there"))
        precondition(store.harness(.codex, on: "there")?.needsWovenUpdate == true)
    }

    // MARK: What the tests use

    static func codex(installed: Bool, follows: Bool = true, version: String = "1.0") -> RuntimeStatus {
        var status = RuntimeStatus(runtime: .codex, name: "Codex", installed: installed, adapterInstalled: true,
                                   version: installed ? version : nil, latestVersion: "2.0")
        if installed { status.installation = RuntimeInstallation(owner: .vendor, path: "/home/me/.local/bin/codex", root: "/home/me/.codex", canUpdate: true) }
        status.followsIntent = follows ? true : nil
        return status
    }

    /// A store connected to this Mac's server and to the one of the machine "there".
    static func machine() async -> (MachinesStore, ServerConnection) {
        let local = ServerConnection(endpoint: .unix(path: "/here"), machineID: "here"), store = MachinesStore()
        let connections = MachineConnections(local: local)
        kept.append(connections)
        store.attach(connections)
        local.connect()
        await store.reload()
        let server = connections.remotes["there"]!
        server.connect()
        await settle()
        return (store, server)
    }

    /// The store holds its connections weakly.
    static var kept: [MachineConnections] = []

    /// Lets everything that can go on without an answer do so.
    static func settle() async { for _ in 0..<200 { await Task.yield() } }

    static func until(_ condition: () -> Bool) async {
        for _ in 0..<10_000 where !condition() { await Task.yield() }
        precondition(condition())
    }
}

@MainActor
final class Gate {
    private var isOpen = false
    private var waiting: [CheckedContinuation<Void, Never>] = []
    func wait() async { if !isOpen { await withCheckedContinuation { waiting.append($0) } } }
    func open() {
        isOpen = true
        for one in waiting { one.resume() }
        waiting = []
    }
}

// MARK: Stand-ins for what reaches a server

/// Answers as the test says, and counts connections as the app's own does.
@MainActor
@Observable
final class ServerConnection {
    struct Link: Hashable, Sendable {
        let connection: UUID
        let generation: Int
    }

    let endpoint: ServerEndpoint?
    private(set) var isConnected = false
    private(set) var remote: Hello?
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private let id = UUID()
    @ObservationIgnored private let machineID: String
    @ObservationIgnored var answer: (ListRuntimes) async throws -> [RuntimeStatus] = { _ in [] }
    @ObservationIgnored var installed: () async throws -> RuntimeStatus = { HarnessReconnectTests.codex(installed: true, version: "2.0") }
    @ObservationIgnored private(set) var installs: [InstallRuntime] = []
    @ObservationIgnored private(set) var lists = 0

    init(endpoint: ServerEndpoint, machineID: String? = nil) {
        self.endpoint = endpoint
        self.machineID = machineID ?? ""
    }

    var link: Link? { isConnected ? Link(connection: id, generation: generation) : nil }
    func start() {}
    func stop() { disconnect() }
    func connect() {
        generation += 1
        remote = Hello(role: .server, machine: WovenProtocol.Machine(id: machineID, name: machineID), appVersion: "")
        isConnected = true
    }
    func disconnect() { isConnected = false }

    func call<R: Request>(_ request: R, over link: Link) async throws -> R.Reply {
        guard link == self.link else { throw ClientError.notConnected }
        return try await call(request)
    }

    func call<R: Request>(_ request: R, timeout: Duration? = nil) async throws -> R.Reply {
        guard isConnected else { throw ClientError.notConnected }
        let reply: Any
        switch request {
        case is ListMachines:
            reply = [MachineStatus(machine: WovenProtocol.Machine(id: "here", name: "Here"), isThisMachine: true, online: true, appVersion: nil),
                     MachineStatus(machine: WovenProtocol.Machine(id: "there", name: "There"), isThisMachine: false, online: true, appVersion: nil,
                                   address: "there", port: 1)]
        case let request as ListRuntimes:
            lists += 1
            reply = try await answer(request)
        case let request as InstallRuntime:
            installs.append(request)
            reply = try await installed()
        default: throw ClientError.notConnected
        }
        return reply as! R.Reply
    }

    func follow<S: Subscription>(_ request: S, reply: @MainActor (S.Reply) -> Void, event: @MainActor (S.Event) -> Void,
                                 failure: @MainActor (ProtocolError) -> Void = { _ in }) async {}
    func once<S: Subscription>(_ request: S, event: @MainActor (S.Event) -> Void) async throws { throw ClientError.notConnected }
}

enum ClientError: LocalizedError {
    case notConnected, machineNotConnected(String), keptChanging
}

enum ThisMachineServer {
    static func start(onlyIfMissing: Bool = false) async throws {}
}
