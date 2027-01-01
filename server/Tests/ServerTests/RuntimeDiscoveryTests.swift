import Foundation
import Synchronization
import Testing
import WovenLibrary
import WovenProtocol
@testable import WovenServerKit

/// A running chat retains its original list, even across an installation.
private final class ChangingRuntime: Runtime {
  let kind = RuntimeKind.piDurable
  struct State {
    var added = false
    var signedIn = true
    var failed = false
    var slowStatus = false
    var partial = false
    var empty = false
    var reads = 0
    var version = "initial"
    var gate: StandInRuntime.Gate?
    var installing: StandInRuntime.Gate?
  }
  let state = Mutex(State())
  func status() async -> RuntimeStatus {
    if state.withLock({ $0.slowStatus }) {
      do { try await Task.sleep(for: .seconds(30)) }
      catch {
        // Cancelled version and sign-in commands can return no version and a failed sign-in.
        return RuntimeStatus(runtime: kind, name: "Fixture", installed: true, signedIn: false)
      }
    }
    return state.withLock { RuntimeStatus(runtime: kind, name: "Fixture", installed: true, version: $0.version, signedIn: $0.signedIn) }
  }
  func install() async throws {
    await state.withLock { $0.installing }?.wait()
    state.withLock { $0.added = true; $0.version = "updated" }
  }
  func open(_ start: RuntimeStart) async throws -> any RuntimeSession {
    let snapshot = state.withLock { value in
      if start.sessionID == "options" { value.reads += 1 }
      return value
    }
    await snapshot.gate?.wait()
    if snapshot.failed { throw RuntimeError.failed("offline") }
    return CatalogSession(snapshot: snapshot)
  }
}

private final class CatalogSession: RuntimeSession {
  let nativeHandle = UUID().uuidString
  let events = AsyncStream<RuntimeEvent> { _ in }
  let snapshot: ChangingRuntime.State
  init(snapshot: ChangingRuntime.State) { self.snapshot = snapshot }
  var configuration: SessionConfiguration { options("main") }
  private func options(_ model: String) -> SessionConfiguration {
    if snapshot.empty { return SessionConfiguration() }
    let models = ["main", "local"] + (snapshot.added ? ["new"] : [])
    let levels = snapshot.added && model == "local" ? ["high"] : ["low"]
    let speeds = model == "new" ? ["standard", "fast-mode"] : []
    return SessionConfiguration(model: model, models: models.map { SessionOption(id: $0, name: $0) },
                                thinkingLevels: levels.map { SessionOption(id: $0, name: $0) },
                                permissionModes: snapshot.added ? [] : [SessionOption(id: "ask", name: "Ask")],
                                speeds: speeds.map { SessionOption(id: $0, name: $0) },
                                commands: snapshot.added ? [] : [SessionCommand(name: "review", detail: "Review")])
  }
  func configure(_ choices: SessionChoices) async throws -> SessionConfiguration {
    if snapshot.partial, choices.model == "local" { throw RuntimeError.failed("model unavailable") }
    return options(choices.model ?? "main")
  }
  func stop() async {}
  func send(_ turn: Turn) async throws {}
  func steer(_ turn: Turn) async throws -> Bool { false }
  func answer(promptID: String, with answer: PromptAnswer) async throws {}
  func interrupt() async throws {}
}

private func start(_ runtime: ChangingRuntime, folder: URL) async throws -> (WovenServer, Client) {
  let socket = "/tmp/wm-options-\(UUID().uuidString.prefix(8)).sock"
  var options = WovenServer.Options(dataFolder: folder, socketPath: socket, listen: nil, appVersion: "test", machineName: "test",
                                    tailnet: StandInTailnet(), runtimes: [runtime])
  options.secretStore = FileSecretStore(file: folder.appendingPathComponent("secrets.json"))
  let server = try await WovenServer.start(options)
  let client = Client(transport: try await connectWebSocket(.unix(path: socket)))
  _ = try await client.open(Hello(role: .ui, machine: Machine(id: "ui", name: "UI"), appVersion: "test"))
  return (server, client)
}

private func waitUntil(_ done: () async throws -> Bool) async throws {
  for _ in 0..<500 {
    if try await done() { return }
    try await Task.sleep(for: .milliseconds(10))
  }
  Issue.record("Timed out waiting for discovery")
}

@Test(.timeLimit(.minutes(1)))
func aSlowRuntimeCannotConfirmAnUpdateFromAnAbsentOrCachedStatus() async throws {
  let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  defer { try? FileManager.default.removeItem(at: folder) }
  let runtime = ChangingRuntime()
  runtime.state.withLock { $0.version = "1.0" }
  let (server, _) = try await start(runtime, folder: folder)
  var router = Router()
  registerRuntimeList(&router, sessions: server.sessions, latestRelease: { _ in NewestRelease(version: "1.1") }, statusLimit: 0.5)
  let caller = Caller(origin: .local, hello: Hello(role: .ui, machine: Machine(id: "ui", name: "UI"), appVersion: "test"))
  func check(slow: Bool) async throws -> RuntimeStatus {
    runtime.state.withLock { $0.slowStatus = slow }
    let params = try EncodedJSON(encoding: ListRuntimes(checkForUpdates: true))
    guard case .reply(let value) = try await router.handle(ListRuntimes.method, params, caller) else {
      throw ProtocolError(.failed, "Expected a runtime list.")
    }
    return try #require(try value.decode([RuntimeStatus].self).first { $0.runtime == runtime.kind })
  }
  let missing = try await check(slow: true)
  #expect(missing.statusTimedOut == true && !missing.installed)
  let fresh = try await check(slow: false)
  #expect(fresh.statusTimedOut == nil && fresh.updateAvailable)
  let cached = try await check(slow: true)
  #expect(cached.statusTimedOut == true && cached.isReady)
  #expect(cached.version == "1.0" && cached.latestVersion == "1.1")
  #expect(!cached.updateAvailable)
  let again = try await check(slow: true)
  #expect(again.statusTimedOut == true && again.version == "1.0" && again.signedIn == true)
  runtime.state.withLock { $0.slowStatus = false }
  await server.stop()
}

@Test(.timeLimit(.minutes(1)))
func installationReplacesTheWholeCatalogWithoutChangingAnOpenChat() async throws {
  let runtime = ChangingRuntime()
  let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  defer { try? FileManager.default.removeItem(at: folder) }
  let (server, client) = try await start(runtime, folder: folder)
  let request = GetRuntimeConfiguration(runtime: runtime.kind)
  #expect(try await client.call(request)?.models.count == 2)
  let updates = try await client.subscribe(SubscribeRuntimeOptions(runtime: runtime.kind))
  let chat = try await client.call(CreateSession(runtime: runtime.kind, title: "Old"))
  #expect(try await client.call(ConfigureSession(sessionID: chat.id, model: "main")).models.count == 2)
  let gate = StandInRuntime.Gate()
  runtime.state.withLock { $0.installing = gate }
  let install = Task { try await client.call(InstallRuntime(runtime: runtime.kind)) }
  try await waitUntil { await gate.waiting == 1 }
  #expect(server.sessions.isInstalling)
  await #expect(throws: ProtocolError.self) { try await client.call(InstallRuntime(runtime: runtime.kind)) }
  await gate.open()
  #expect(try await install.value.version == "updated")
  #expect(!server.sessions.isInstalling)
  var iterator = updates.events.makeAsyncIterator()
  let latest = try #require(try await iterator.next())
  #expect(latest.models.map(\.id) == ["main", "local", "new"])
  #expect(latest.modelThinkingLevels?["local"]?.map(\.id) == ["high"])
  #expect(latest.modelSpeeds["new"]?.map(\.id) == ["standard", "fast-mode"])
  #expect(latest.commands.isEmpty && latest.permissionModes.isEmpty)
  let old = try await client.call(ConfigureSession(sessionID: chat.id, model: "local"))
  #expect(old.models.count == 2 && old.thinkingLevels.first?.id == "low")
  #expect(try await client.call(request) == latest)
  // A new sign-in cannot reuse the old account's speeds, even when its
  // catalog probe fails and the last usable model list stays available.
  runtime.state.withLock { $0.failed = true }
  await server.sessions.credentialsChanged(runtime.kind)
  try await waitUntil { await !server.sessions.discovery(runtime.kind).refreshing }
  let afterSignIn = try #require(try await client.call(request))
  #expect(afterSignIn.models == latest.models && afterSignIn.modelSpeeds.isEmpty)
  await server.stop()
}

@Test(.timeLimit(.minutes(1)))
func cachedOptionsSurviveFailedDiscoveryAndRetryWithoutAUserRestart() async throws {
  let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  defer { try? FileManager.default.removeItem(at: folder) }
  let runtime = ChangingRuntime()
  let (first, original) = try await start(runtime, folder: folder)
  let request = GetRuntimeConfiguration(runtime: runtime.kind)
  let cached = try #require(try await original.call(request))
  await first.stop()

  runtime.state.withLock { $0.empty = true }
  let (server, client) = try await start(runtime, folder: folder)
  await server.sessions.learnAll()
  #expect(try await client.call(request) == cached)
  let failed = await server.sessions.discovery(runtime.kind)
  #expect(failed.lastSuccess == nil && failed.failure != nil)
  #expect(runtime.state.withLock { $0.reads } == 2)

  runtime.state.withLock { $0.empty = false; $0.failed = true }
  #expect(try await client.call(InstallRuntime(runtime: runtime.kind)).isReady)
  #expect(await server.sessions.discovery(runtime.kind).failure != nil)
  #expect(try await client.call(request) == cached)
  #expect(!server.sessions.isInstalling)
  runtime.state.withLock { $0.failed = false; $0.partial = true; $0.added = true }
  await server.sessions.recheckCatalogs(at: .now + .seconds(301))
  try await waitUntil { await !server.sessions.discovery(runtime.kind).refreshing }
  let partial = try #require(try await client.call(request))
  #expect(partial.models.count == 3)
  #expect(partial.modelThinkingLevels?["local"] == cached.modelThinkingLevels?["local"])
  #expect(await server.sessions.discovery(runtime.kind).failure != nil)

  #expect(await server.sessions.discovery(runtime.kind).lastSuccess != nil)
  await server.sessions.recheckCatalogs(at: .now + .seconds(301))
  #expect(await !server.sessions.discovery(runtime.kind).refreshing)
  runtime.state.withLock { $0.partial = false }
  _ = try await client.call(GetRuntimeDiscovery(refresh: true))
  try await waitUntil { await !server.sessions.discovery(runtime.kind).refreshing }
  #expect(try await client.call(request)?.modelThinkingLevels?["local"]?.first?.id == "high")
  runtime.state.withLock { $0.added = false }
  await server.sessions.recheckCatalogs(at: .now + .seconds(1801))
  try await waitUntil { await !server.sessions.discovery(runtime.kind).refreshing }
  #expect(try await client.call(request) == cached)
  await server.stop()
}

@Test(.timeLimit(.minutes(1)))
func anObsoleteReadIsDiscardedAndProviderChangesReachNewChats() async throws {
  let runtime = ChangingRuntime()
  let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  defer { try? FileManager.default.removeItem(at: folder) }
  let (server, client) = try await start(runtime, folder: folder)
  let gate = StandInRuntime.Gate()
  runtime.state.withLock { $0.gate = gate }
  let request = GetRuntimeConfiguration(runtime: runtime.kind)
  let first = Task { try await client.call(request) }
  try await waitUntil { await gate.waiting == 1 }
  runtime.state.withLock { $0.added = true }
  for _ in 0..<5 { await server.sessions.readAgain(runtime.kind) }
  await gate.open()
  #expect(try await first.value?.models.count == 3)
  #expect(runtime.state.withLock { $0.reads } == 2)

  runtime.state.withLock { $0.added = false }
  _ = try await client.call(SetSetting(key: "piDurable", value: .object(["providers": .array([])])))
  try await waitUntil { try await client.call(request)?.models.count == 2 }
  runtime.state.withLock { $0.added = true }
  _ = try await client.call(SetAPIKey(provider: "fixture", key: "fake"))
  try await waitUntil { try await client.call(request)?.models.count == 3 }
  runtime.state.withLock { $0.added = false; $0.version = "external" }
  _ = try await client.call(ListRuntimes())
  try await waitUntil { try await client.call(request)?.models.count == 2 }
  runtime.state.withLock { $0.signedIn = false }
  #expect(try await client.call(InstallRuntime(runtime: runtime.kind)).signedIn == false)
  #expect(try await client.call(request) == nil)
  await server.stop()
}

@Test func aDeliberatelyEmptyPiProviderListCanClearOldOptions() async throws {
  let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  defer { try? FileManager.default.removeItem(at: folder) }
  let library = try await Library.open(folder: folder, machineName: "Host")
  let secrets = try await Secrets.open(library: library, store: FileSecretStore(file: folder.appendingPathComponent("secrets.json")))
  let pi = PiDurableRuntime(dataFolder: folder)
  pi.credentials.attach(secrets)
  try await secrets.setAPIKey("fixture", "key")
  #expect(await !pi.noProvidersEnabled())
  _ = try await library.setSetting("piDurable", to: .object(["providers": .array([])]))
  #expect(await pi.noProvidersEnabled())
  let cursor = library.changed
  _ = try await library.setSetting("unrelated", to: .string("changed"))
  for name in [Secrets.gitHubKey, Secrets.gitHubToken, GatewayStore.secretPrefix + "example"] {
    try await secrets.setSecret(name, Data("example".utf8))
    try await secrets.setSecret(name, nil)
  }
  #expect(try await !library.piCatalogChanged(after: cursor))
  _ = try await library.setSetting("piDurable." + library.machineID, to: .object(["providers": .array([.string("fixture")])]))
  #expect(try await library.piCatalogChanged(after: cursor))
  #expect(await !pi.noProvidersEnabled())
  let withKey = library.changed
  try await secrets.setAPIKey("fixture", nil)
  #expect(try await library.piCatalogChanged(after: withKey))
  #expect(await pi.noProvidersEnabled())
  await library.close()
}

@Test func aChatBeforeDiscoveryCannotReplaceSyncedOptionsOrSupplyAnotherMachinesDraft() async throws {
  let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  defer { try? FileManager.default.removeItem(at: folder) }
  let library = try await Library.open(folder: folder, machineName: "Host")
  let configurations = RuntimeConfigurations(library: library)
  let key = RuntimeOptions.setting(.piDurable)
  let synced = RuntimeOptions(models: [SessionOption(id: "remote", name: "Remote")],
                              commands: [SessionCommand(name: "review", detail: "Review")])
  _ = try await library.setSetting(key, to: JSONValue(encoding: synced))
  await configurations.refresh(.piDurable)
  #expect(configurations.localOptions(.piDurable) == nil)
  #expect(configurations.configuration(.piDurable)?.models == synced.models)
  let chat = SessionConfiguration(model: "local", models: [SessionOption(id: "local", name: "Local")])
  configurations.observe(.piDurable, chat)
  _ = await configurations.lastChoices(.piDurable)
  #expect(try await library.setting(key)?.value.decode(RuntimeOptions.self) == synced)
  configurations.unavailable(.piDurable)
  configurations.observe(.piDurable, chat)
  #expect(configurations.localOptions(.piDurable) == nil)
  await library.close()
}
