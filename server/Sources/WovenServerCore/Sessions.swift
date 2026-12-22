import Foundation
import Synchronization
import WovenLibrary
import WovenProtocol

/// A subscriber fell too far behind; its subscription ends so it can subscribe again.
package struct SubscriberTooSlow: Error, CustomStringConvertible {
  package var description: String { "This subscriber fell too far behind. Subscribe again." }
  package init() {}
}

/// Why a session `SessionManager.start` created took no first message:
/// `reason`, as the caller reads it; `refused`, a choice was what failed.
/// `kept`: the session's id when a message reached it meanwhile, so it was
/// kept; nil when it was removed.
package struct SessionNotStarted: Error {
  package let reason: String
  package let refused: Bool
  package let kept: String?
}

/// What this machine's sessions are doing, for lists: every session that is
/// not idle, and the subscribers that hear each change.
package final class RunBoard: Sendable {
  private struct State {
    package var states: [String: SessionRunState] = [:]
    package var subscribers: [UUID: AsyncStream<SessionRunState>.Continuation] = [:]
  }

  private let state = Mutex(State())

  package func set(_ value: SessionRunState) {
    let subscribers = state.withLock { state -> [AsyncStream<SessionRunState>.Continuation] in
      let idle = value.run == .idle && value.awaiting == nil
      guard state.states[value.sessionID] != value, !(idle && state.states[value.sessionID] == nil) else { return [] }
      state.states[value.sessionID] = idle ? nil : value
      return Array(state.subscribers.values)
    }
    for subscriber in subscribers { subscriber.yield(value) }
  }

  /// Every session that is not idle now.
  package var current: [SessionRunState] { state.withLock { Array($0.states.values) } }

  package func subscribe() -> ([SessionRunState], AsyncStream<SessionRunState>) {
    let (stream, continuation) = AsyncStream<SessionRunState>.makeStream(bufferingPolicy: .bufferingNewest(4096))
    let id = UUID()
    let current = state.withLock { state in
      state.subscribers[id] = continuation
      return Array(state.states.values)
    }
    continuation.onTermination = { [weak self] _ in _ = self?.state.withLock { $0.subscribers.removeValue(forKey: id) } }
    return (current, stream)
  }
}

/// What each runtime offers a new session before its process has started:
/// what it last reported on this machine, kept on disk, else what it last
/// reported on any machine (`RuntimeOptions`, a synced setting, read again
/// when a view asks). It writes that setting when this machine's own lists
/// or slash commands change, and the choices each runtime was last used with
/// (`RuntimeChoices.lastUsedSetting`).
package final class RuntimeConfigurations: Sendable {
  private let known: Mutex<[RuntimeKind: SessionConfiguration]>
  /// Kept on disk, so Settings can offer a runtime's options after a restart.
  private let file: URL?
  /// What each runtime last reported on any machine, as this library last held it.
  private let shared = Mutex<[RuntimeKind: RuntimeOptions]>([:])
  /// Runtimes whose synced lists this server has made sure exist since it started.
  private let offered = Mutex<Set<RuntimeKind>>([])
  private let library: Library?
  /// The settings this writes, one after another, so none overtakes an earlier one.
  private let writes = Mutex<Task<Void, Never>?>(nil)

  package init(file: URL? = nil, library: Library? = nil) {
    self.file = file
    self.library = library
    known = Mutex(Self.read(file, as: SessionConfiguration.self))
  }

  /// Only discovery replaces a catalog. A chat may be using an older CLI or
  /// SDK, and its folder can contribute commands of its own. Until discovery
  /// has supplied the lists, chat reports may fill holes, never replace them.
  package func observe(_ kind: RuntimeKind, _ report: SessionConfiguration) {
    guard !report.models.isEmpty || !report.permissionModes.isEmpty else { return }
    known.withLock { known in
      guard !offered.withLock({ $0.contains(kind) }) else { return }
      var options = known[kind] ?? SessionConfiguration(model: report.model, thinking: report.thinking,
        permission: report.permission, models: report.models, thinkingLevels: report.thinkingLevels,
        permissionModes: report.permissionModes)
      if let model = report.model, options.models.contains(where: { $0.id == model }), options.modelThinkingLevels?[model] == nil {
        var levels = options.modelThinkingLevels ?? [:]
        levels[model] = report.thinkingLevels
        options.modelThinkingLevels = levels
        if report.speeds.count > 1 { options.modelSpeeds[model] = report.speeds }
      }
      guard known[kind] != options else { return }
      known[kind] = options
      Self.write(known, to: file)
      // A first chat may seed a missing synced list and fill gaps in its
      // levels. It cannot replace any machine's discovered catalog.
      publish(kind, options, onlyIfMissing: true, observation: true)
    }
  }

  /// The options and the levels of all models are saved together. No observer
  /// can see the temporary model selections made while reading the catalog.
  package func replace(_ kind: RuntimeKind, _ configuration: SessionConfiguration) {
    known.withLock { known in
      let changed = known[kind] != configuration
      if changed {
        known[kind] = configuration
        Self.write(known, to: file)
      }
      let first = offered.withLock { $0.insert(kind).inserted }
      if changed || first { publish(kind, configuration, onlyIfMissing: !changed) }
    }
  }

  /// A signed-out or uninstalled runtime must not inherit another machine's
  /// models. Keep an empty local report and leave other machines' lists alone.
  package func unavailable(_ kind: RuntimeKind) {
    known.withLock { known in
      _ = offered.withLock { $0.insert(kind) }
      let empty = SessionConfiguration()
      guard known[kind] != empty else { return }
      known[kind] = empty
      Self.write(known, to: file)
    }
  }

  /// Account speeds live only in this machine's snapshot, never in
  /// RuntimeOptions. Clear them even if the next discovery fails.
  package func forgetSpeeds(_ kind: RuntimeKind) -> Bool {
    known.withLock { known in
      guard var options = known[kind], !options.modelSpeeds.isEmpty || !options.speeds.isEmpty else { return false }
      options.modelSpeeds = [:]
      options.speeds = []
      options.speed = nil
      known[kind] = options
      Self.write(known, to: file)
      return true
    }
  }

  package func speeds(_ kind: RuntimeKind, model: String) -> [SessionOption]? {
    own(kind)?.modelSpeeds[model]
  }

  /// What `kind` offers here: its own last report, else the one any machine last made.
  package func configuration(_ kind: RuntimeKind) -> SessionConfiguration? {
    if let own = own(kind) { return own.models.isEmpty && own.permissionModes.isEmpty ? nil : own }
    return shared.withLock { $0[kind] }.map {
      var options = SessionConfiguration(models: $0.models, thinkingLevels: $0.thinkingLevels, permissionModes: $0.permissionModes,
                                         commands: $0.commands)
      options.modelThinkingLevels = $0.modelThinkingLevels
      return options
    }
  }

  /// A draft must never mistake another machine's fallback for local discovery.
  package func localOptions(_ kind: RuntimeKind) -> SessionConfiguration? {
    guard let options = own(kind), !options.models.isEmpty || !options.permissionModes.isEmpty else { return nil }
    return options
  }

  /// What `kind` last reported on this machine, if it has run here.
  package func own(_ kind: RuntimeKind) -> SessionConfiguration? { known.withLock { $0[kind] } }

  /// Only the local catalog can authorize a CLI flag, before the session
  /// can say what this installation and account offer.
  package func prepare(_ start: inout RuntimeStart, for kind: RuntimeKind) {
    start.offeredModels = own(kind)?.models.map(\.id) ?? []
    if let model = start.launchModel { start.offeredThinking = own(kind)?.modelThinkingLevels?[model]?.map(\.id) ?? [] }
  }

  /// The thinking levels `model` itself last offered, here or on any machine.
  package func thinkingLevels(_ kind: RuntimeKind, model: String) -> [SessionOption]? {
    if let own = own(kind) {
      guard own.models.contains(where: { $0.id == model }) else { return nil }
      if let levels = own.modelThinkingLevels?[model] { return levels }
    }
    return shared.withLock { $0[kind]?.modelThinkingLevels[model] }
  }

  /// A harness with the model and thinking level a session reports, or for
  /// what it does not say, those it was given, each named as the runtime
  /// names it, from what it reports or else last reported here or anywhere.
  package func stamp(_ kind: RuntimeKind, _ reported: SessionConfiguration = SessionConfiguration(), model given: String?,
             thinking givenThinking: String?) -> RuntimeStamp {
    let model = reported.model ?? given
    let thinking = reported.model == nil ? givenThinking : reported.thinking
    let models = reported.models.isEmpty ? configuration(kind)?.models ?? [] : reported.models
    let levels = reported.thinkingLevels.isEmpty
      ? model.flatMap { thinkingLevels(kind, model: $0) } ?? [] : reported.thinkingLevels
    return RuntimeStamp(runtime: kind, model: model, modelName: models.first { $0.id == model }?.name,
                        thinking: thinking, thinkingName: levels.first { $0.id == thinking }?.name)
  }

  /// The name `kind` gives its permission mode `mode`, as it last reported it.
  package func permissionName(_ kind: RuntimeKind, _ mode: String?) -> String? {
    guard let mode else { return nil }
    return configuration(kind)?.permissionModes.first { $0.id == mode }?.name
  }

  /// Every thinking level any of `kind`'s models offered, here or on any machine.
  package func allThinkingLevels(_ kind: RuntimeKind) -> [SessionOption] {
    let own = own(kind)?.modelThinkingLevels ?? [:]
    let theirs = shared.withLock { $0[kind]?.modelThinkingLevels ?? [:] }
    var seen = Set<String>()
    return ((configuration(kind)?.thinkingLevels ?? []) + own.values.joined() + theirs.values.joined())
      .filter { seen.insert($0.id).inserted }
  }

  /// Reads what `kind` last reported on any machine again: another machine
  /// may have written it since, with levels of models not seen here.
  package func refresh(_ kind: RuntimeKind) async {
    guard let library else { return }
    let read = ((try? await library.setting(RuntimeOptions.setting(kind)))?.value).flatMap { try? $0.decode(RuntimeOptions.self) }
    shared.withLock { $0[kind] = read }
  }

  /// What `kind` was last used with on any machine, once this machine's
  /// writes of it are done.
  package func lastChoices(_ kind: RuntimeKind) async -> RuntimeChoices {
    await writes.withLock { $0 }?.value
    guard let library else { return RuntimeChoices() }
    return RuntimeChoices((try? await library.setting(RuntimeChoices.lastUsedSetting(kind)))?.value)
  }

  /// Records what the person chose in a chat over what `kind` was last used
  /// with, read in the same turn of the writes, so two changes made at once
  /// both hold.
  package func record(_ kind: RuntimeKind, updating: @escaping @Sendable (RuntimeChoices) -> RuntimeChoices) async {
    await enqueue { library in
      let key = RuntimeChoices.lastUsedSetting(kind)
      let stored = RuntimeChoices((try? await library.setting(key))?.value)
      let updated = updating(stored)
      guard !updated.isEmpty, updated != stored else { return }
      _ = try? await library.setSetting(key, to: updated.json)
    }?.value
  }

  /// Records what the person chose or started a chat with as what `kind`
  /// was last used with, for every machine's next new session.
  package func record(_ kind: RuntimeKind, _ choices: RuntimeChoices) async {
    guard !choices.isEmpty else { return }
    await enqueue { library in
      let key = RuntimeChoices.lastUsedSetting(kind)
      guard RuntimeChoices((try? await library.setting(key))?.value) != choices else { return }
      _ = try? await library.setSetting(key, to: choices.json)
    }?.value
  }

  /// What a runtime opened with, as what `kind` was last used with only
  /// while nothing is: a later open never takes the place of a choice.
  package func seed(_ kind: RuntimeKind, _ choices: RuntimeChoices) {
    guard !choices.isEmpty else { return }
    enqueue { library in
      let key = RuntimeChoices.lastUsedSetting(kind)
      let stored = try? await library.setting(key)
      guard stored == nil else { return }
      _ = try? await library.setSetting(key, to: choices.json)
    }
  }

  /// Publish a discovery as one snapshot. Keep the levels of other machines'
  /// models, replacing every local model's levels, including an empty list.
  private func publish(_ kind: RuntimeKind, _ configuration: SessionConfiguration, onlyIfMissing: Bool, observation: Bool = false) {
    enqueue { library in
      let key = RuntimeOptions.setting(kind)
      let stored = try? await library.setting(key)
      let current = stored.flatMap { try? $0.value.decode(RuntimeOptions.self) }
      if onlyIfMissing, stored != nil {
        guard observation, var options = current else { return }
        for (model, levels) in configuration.modelThinkingLevels ?? [:]
          where options.modelThinkingLevels[model] == nil && options.models.contains(where: { $0.id == model }) {
          options.modelThinkingLevels[model] = levels
        }
        guard options != current, let value = try? JSONValue(encoding: options) else { return }
        _ = try? await library.setSetting(key, to: value)
        return
      }
      var levels = current?.modelThinkingLevels ?? [:]
      for (model, offered) in configuration.modelThinkingLevels ?? [:] { levels[model] = offered }
      let options = RuntimeOptions(models: configuration.models, thinkingLevels: configuration.thinkingLevels,
                                   modelThinkingLevels: levels, permissionModes: configuration.permissionModes,
                                   commands: configuration.commands)
      guard options != current, let value = try? JSONValue(encoding: options) else { return }
      _ = try? await library.setSetting(key, to: value)
    }
  }

  /// Runs `write` after every write asked for before it; the task, to wait for it.
  @discardableResult
  private func enqueue(_ write: @escaping @Sendable (Library) async -> Void) -> Task<Void, Never>? {
    guard let library else { return nil }
    return writes.withLock { last in
      let previous = last
      let task = Task {
        await previous?.value
        await write(library)
      }
      last = task
      return task
    }
  }

  private static func read<Value: Decodable>(_ file: URL?, as: Value.Type) -> [RuntimeKind: Value] {
    let saved = file.flatMap { try? Data(contentsOf: $0) }
      .flatMap { try? JSONDecoder().decode([String: Value].self, from: $0) } ?? [:]
    return Dictionary(saved.map { (RuntimeKind(rawValue: $0.key), $0.value) }, uniquingKeysWith: { first, _ in first })
  }

  private static func write<Value: Encodable>(_ all: [RuntimeKind: Value], to file: URL?) {
    guard let file else { return }
    let saved = Dictionary(all.map { ($0.key.rawValue, $0.value) }, uniquingKeysWith: { first, _ in first })
    try? JSONEncoder().encode(saved).write(to: file, options: .atomic)
  }
}

/// The sessions this machine owns, each with its host while it is in use.
package actor SessionManager {
  private let library: Library
  private let runtimes: [RuntimeKind: any Runtime]
  private let scratch: URL
  /// Where the git work of chats that moved here is checked out, when it
  /// cannot be in their folder itself (`CodeMove`), and of new chats started
  /// in a new worktree.
  package nonisolated let worktrees: URL
  /// Where this machine makes folders: a chat moved out of every folder
  /// clones its repository here.
  private let foldersRoot: URL
  /// The Woven MCP, and the MCP gateway's servers, a runtime is given for
  /// each grant, where this host offers them.
  private let toolAccess: (@Sendable (ToolGrant) async -> ToolAccess?)?
  /// The git work that moves with a chat; nil on a host without git (a
  /// device), where a chat's code stays where it is.
  package nonisolated let code: (any CodeMoving)?
  /// How a moving chat reaches another machine's server.
  private var handOff: HandOff?
  /// Chats another machine is handing to this one now (`take`).
  private var taking: Set<String> = []
  private var hosts: [String: SessionHost] = [:]
  private var watcher: Task<Void, Never>?
  /// Sessions the person has just started here, until their host exists:
  /// only what those open with may say what a runtime was last used with.
  private var createdByPerson: Set<String> = []
  package nonisolated let board = RunBoard()
  package nonisolated let configurations: RuntimeConfigurations
  /// The catalog a session's runtime is given in its own process, where the
  /// host offers no bridge.
  package nonisolated let inProcessTools = ToolsLink()
  /// Told of the person's first message in each session, for its title.
  package nonisolated let firstMessages = FirstMessageHook()
  /// Told when a turn of a runtime that keeps its own history ends.
  package nonisolated let historyTurns = HistoryTurnHook()
  /// Told of each session's prompts, for its parent, and asked what its
  /// turns are told of its subagents (`Subagents`).
  package nonisolated let subagentEvents = SubagentHook()
  /// Told when a session's agent ran something that may change the pull
  /// requests it links (`PullRequestWatcher`).
  package nonisolated let pullRequestEvents = PullRequestHook()

  package init(library: Library, runtimes: [any Runtime], scratch: URL, worktrees: URL? = nil, foldersRoot: URL? = nil,
               toolAccess: (@Sendable (ToolGrant) async -> ToolAccess?)? = nil, code: (any CodeMoving)? = nil) {
    self.toolAccess = toolAccess
    self.code = code
    self.library = library
    self.runtimes = Dictionary(runtimes.map { ($0.kind, $0) }, uniquingKeysWith: { first, _ in first })
    self.scratch = scratch
    self.worktrees = worktrees ?? scratch.appendingPathComponent("worktrees", isDirectory: true)
    self.foldersRoot = foldersRoot ?? scratch.appendingPathComponent("folders", isDirectory: true)
    configurations = RuntimeConfigurations(file: scratch.appendingPathComponent("runtime-options.json"), library: library)
  }

  /// Sends another machine's server, by its machine's id, `CheckTakeSession`
  /// before a chat moves there, then `TakeSession` to hand it over.
  package struct HandOff: Sendable {
    package let check: @Sendable (CheckTakeSession, String) async throws -> Void
    package let take: @Sendable (TakeSession, String) async throws -> Session

    package let reaches: @Sendable (String) async -> Bool

    package init(check: @escaping @Sendable (CheckTakeSession, String) async throws -> Void,
                 take: @escaping @Sendable (TakeSession, String) async throws -> Session,
                 reaches: @escaping @Sendable (String) async -> Bool = { _ in false }) {
      self.check = check
      self.take = take
      self.reaches = reaches
    }
  }

  package func handOff(_ handOff: HandOff) { self.handOff = handOff }

  package func supports(_ kind: RuntimeKind) -> Bool { runtimes[kind] != nil }
  /// That this machine lacks a runtime, and the ones it has, by the names tools take.
  package func missing(_ name: String) -> String {
    "This device has no \(name) runtime. It has \(runtimes.keys.map(\.rawValue).sorted().joined(separator: ", "))."
  }
  package var allRuntimes: [any Runtime] { Array(runtimes.values) }
  package func installed(_ kind: RuntimeKind) {
    for host in hosts.values { Task { await host.checkUpdate(kind) } }
  }

  package func runtime(_ kind: RuntimeKind) -> (any Runtime)? { runtimes[kind] }

  nonisolated let optionChanges = RuntimeOptionChanges()

  /// A cached answer keeps the picker usable while discovery runs. With no
  /// local answer, wait for the first read rather than offering another
  /// machine's list where this runtime can answer for itself.
  package func offers(_ kind: RuntimeKind) async -> SessionConfiguration? {
    let read = refreshIfDue(kind, at: .now)
    if configurations.own(kind) == nil { await read?.value }
    return configurations.localOptions(kind)
  }

  /// Recheck providers that change their catalogs without a CLI update,
  /// even while the desktop window is closed. Requests also check expiry.
  package func learnAll() async {
    guard !closing else { return }
    if timer == nil {
      timer = Task { [weak self] in
        while !Task.isCancelled {
          do { try await Task.sleep(for: .seconds(300)) } catch { return }
          guard let self else { return }
          await self.recheckCatalogs()
        }
      }
    }
    let reads = runtimes.keys.compactMap { refreshIfDue($0, at: .now) }
    for read in reads { await read.value }
  }

  private var timer: Task<Void, Never>?
  private var closing = false
  private struct Discovery {
    var reading: Task<Void, Never>?
    /// A request while a read is running supersedes it. Multiple requests
    /// share the next read and any of them can request a local server check.
    var requested: Bool?
    var status: RuntimeStatus?
    var nextRead: ContinuousClock.Instant?
    var lastSuccess: Date?
    var failure: String?
  }
  private var discoveries: [RuntimeKind: Discovery] = [:]

  package func discovery(_ kind: RuntimeKind) -> (lastSuccess: Date?, refreshing: Bool, failure: String?) {
    let state = discoveries[kind]
    return (state?.lastSuccess, state?.reading != nil, state?.failure)
  }

  /// Wait for the first sync before writing this machine's options and
  /// initial choices, so they don't win over ones not received yet.
  private var settled: @Sendable () async -> Bool = { true }
  package func settle(on settled: @escaping @Sendable () async -> Bool) { self.settled = settled }

  package func recheckCatalogs(at now: ContinuousClock.Instant = .now) {
    for kind in runtimes.keys { _ = refreshIfDue(kind, at: now) }
  }

  private func refreshIfDue(_ kind: RuntimeKind, at now: ContinuousClock.Instant) -> Task<Void, Never>? {
    if let read = discoveries[kind]?.reading { return read }
    // Direct reads can recheck the device's sign-ins on request. A Keychain
    // change doesn't go through the library's settings watcher.
    if let next = discoveries[kind]?.nextRead, now < next, !(runtimes[kind] is any RuntimeOptionSource) { return nil }
    readAgain(kind)
    return discoveries[kind]?.reading
  }

  private nonisolated let installing = Mutex<Set<RuntimeKind>>([])
  package nonisolated var isInstalling: Bool { installing.withLock { !$0.isEmpty } }

  /// The installer finishing does not yet make the changed lists available.
  /// Wait for a read begun after the installation, even if one was in flight.
  func install(_ runtime: any Runtime) async throws -> RuntimeStatus {
    let kind = runtime.kind
    guard !closing, installing.withLock({ $0.insert(kind).inserted }) else {
      throw ProtocolError(.busy, "This harness is already being installed or the server is stopping.")
    }
    defer { _ = installing.withLock { $0.remove(kind) } }
    try await runtime.install()
    installed(kind)
    readAgain(kind, checkLocalServers: false)
    if [.claudeCode, .codex, .grokBuild].contains(kind) { readAgain(.piDurable, checkLocalServers: false) }
    await discoveries[kind]?.reading?.value
    guard let state = discoveries[kind], let status = state.status, status.isReady, !closing else {
      throw ProtocolError(.failed, "The harness was not ready after installation.")
    }
    // Catalog errors are reported independently. Retrying an already
    // successful SDK installation cannot repair an offline provider.
    return status
  }

  /// A CLI, adapter, account or SDK can change outside Woven Matter.
  func observed(_ status: RuntimeStatus) {
    let kind = status.runtime
    guard let previous = discoveries[kind]?.status else { return }
    guard status.installed != previous.installed || status.version != previous.version ||
          status.adapterVersion != previous.adapterVersion || status.adapterInstalled != previous.adapterInstalled ||
          status.signedIn != previous.signedIn || status.accounts != previous.accounts else { return }
    discoveries[kind]?.status = status
    credentialsChanged(kind)
  }

  /// Pi Durable uses the subscriptions Claude Code, Codex and Grok Build are signed in to.
  package func credentialsChanged(_ kind: RuntimeKind) {
    if configurations.forgetSpeeds(kind) { optionChanges.send(kind) }
    readAgain(kind, checkLocalServers: false)
    if [.claudeCode, .codex, .grokBuild].contains(kind) { readAgain(.piDurable, checkLocalServers: false) }
  }

  package func readAgain(_ kind: RuntimeKind, checkLocalServers: Bool = true) {
    guard !closing, let runtime = runtimes[kind] else { return }
    var state = discoveries[kind] ?? Discovery()
    state.requested = (state.requested ?? false) || checkLocalServers
    if state.reading == nil { state.reading = Task { await self.learn(runtime) } }
    discoveries[kind] = state
  }

  private func learn(_ runtime: any Runtime) async {
    let kind = runtime.kind
    let deadline = ContinuousClock.now + .seconds(60)
    while !Task.isCancelled, !(await settled()), ContinuousClock.now < deadline {
      try? await Task.sleep(for: .milliseconds(500))
    }
    while !Task.isCancelled, let checkServers = discoveries[kind]?.requested {
      discoveries[kind]?.requested = nil
      let status = await runtime.status()
      discoveries[kind]?.status = status
      let available = status.installed && status.signedIn != false
      var failure: String?
      var options: SessionConfiguration?
      if available && !Task.isCancelled {
        if checkServers, let pi = runtime as? any LocalModelDiscovery {
          do { try await pi.refreshLocalModels() }
          catch { failure = "Could not refresh every local model server." }
        }
        if !Task.isCancelled, discoveries[kind]?.requested == nil {
          let directory = scratch.appendingPathComponent("options", isDirectory: true)
          if let result = await Self.readOptions(runtime, in: directory, previous: configurations.own(kind)) {
            options = result.configuration
            if result.partial { failure = "Could not read every model’s thinking levels." }
          } else {
            failure = "Could not read this harness’s options."
          }
        }
      }
      // A change during any await makes the entire result obsolete.
      guard !closing, discoveries[kind]?.requested == nil else { continue }
      if let options, !options.models.isEmpty || !options.permissionModes.isEmpty {
        configurations.replace(kind, options)
        configurations.seed(kind, RuntimeChoices(model: options.model, thinking: options.thinking, permission: options.permission))
      } else if !available || options != nil {
        configurations.unavailable(kind)
      }
      discoveries[kind]?.failure = failure
      // A usable catalog can have a warning for a saved server or a
      // single model. Only retry the whole probe early when it failed.
      if options != nil { discoveries[kind]?.lastSuccess = Date() }
      discoveries[kind]?.nextRead = .now + .seconds(options != nil ? 1800 : 300)
      optionChanges.send(kind)
    }
    discoveries[kind]?.reading = nil
  }

  /// Read without a chat. A failed read never passes because a cache exists.
  /// A failed model switch retains that model's last known levels until retry.
  private static func readOptions(_ runtime: any Runtime, in directory: URL, previous: SessionConfiguration?) async
    -> (configuration: SessionConfiguration, partial: Bool)? {
    if let source = runtime as? any RuntimeOptionSource {
      return await source.readOptions().map { ($0, false) }
    }
    try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let start = RuntimeStart(sessionID: "options", directory: directory.path, nativeHandle: nil, openLimit: .seconds(30))
    guard let session = try? await runtime.open(start) else { return nil }
    let watchdog = Task {
      try await Task.sleep(for: .seconds(60))
      await session.stop()
    }
    let opened = await session.configuration
    var speeds: [String: [SessionOption]] = [:]
    var levels: [String: [SessionOption]] = [:]
    var partial = false
    if let model = opened.model { levels[model] = opened.thinkingLevels }
    for model in opened.models where model.id != opened.model {
      if Task.isCancelled { break }
      if let configured = try? await session.configure(SessionChoices(model: model.id)), configured.model == model.id {
        levels[model.id] = configured.thinkingLevels
        if configured.speeds.count > 1 { speeds[model.id] = configured.speeds }
      } else {
        partial = true
        levels[model.id] = previous?.modelThinkingLevels?[model.id]
      }
    }
    // Back on the model it opened with, as it reports it now: what it said
    // meanwhile (Codex its sign-in) is in it.
    var back = opened
    if let model = opened.model {
      if let configured = try? await session.configure(SessionChoices(model: model)), configured.model == model {
        back = configured
        levels[model] = back.thinkingLevels
      }
      if back.speeds.count > 1 { speeds[model] = back.speeds }
    }
    watchdog.cancel()
    await runtime.discard(session)
    if opened.models.isEmpty && opened.permissionModes.isEmpty {
      guard let pi = runtime as? any LocalModelDiscovery, await pi.noProvidersEnabled() else { return nil }
    }
    back.goal = nil
    back.modelThinkingLevels = levels
    back.modelSpeeds = speeds
    return (back, partial)
  }

  /// Says in each chat whose turn was cut short by the last stop that it was,
  /// then watches the library for sessions deleted elsewhere.
  package func start() async {
    for (sessionID, handingOver) in (try? await library.sessionsStoppedMidTurn()) ?? [] {
      // A turn's end clears its flag in the same write, so a flag still set
      // is a turn that never ended. One that was handing its native session
      // what it missed, with nothing said yet, may or may not have reached
      // it, so a new one is given the conversation so far. Any other that
      // said nothing left its native session where it began, as a stopped
      // one does, so the next message gives its message again.
      if handingOver { try? await library.distrustNativeSession(sessionID) } else { try? await library.setTurnRunning(sessionID, false) }
      guard (try? await library.session(sessionID)) != nil else { continue }
      let text = handingOver
        ? "The server stopped before the agent answered, so the next message goes to a new session, given the conversation so far."
        : "The server stopped while this reply was being written, so it may be cut short."
      _ = try? await library.appendItem(sessionID: sessionID, content: .notice(Notice(kind: .interrupted, text: text)))
    }
    let library = self.library
    let watchesPi = runtimes[.piDurable] != nil
    let initial = library.changed
    let changes = library.changes()
    watcher = Task { [weak self] in
      var last = initial
      for await change in changes {
        if watchesPi, (try? await library.piCatalogChanged(after: last)) == true {
          await self?.readAgain(.piDurable, checkLocalServers: false)
        }
        last = change
        await self?.closeDeleted(); await self?.closeTaken(); await self?.restoreHarnesses()
      }
    }
  }

  /// Creates a session on this machine, in `directory`, its folder's
  /// directory or a scratch directory of its own, with its choices
  /// (`newChoices`) in the same write, and replies. Its runtime starts
  /// meanwhile, with those, so it is ready when the person sends; until
  /// then the chat shows them, with the options the runtime last reported.
  /// `byPerson`: the person started it, so what it would start with unasked
  /// is what the runtime was last used with, written before the reply.
  /// `asked`: choices over those, which change nothing the person's next new
  /// session starts with until the person's own take (`chosenByPerson`); an
  /// asked model's level is what a new chat with that model would start with.
  /// `tools`: the groups of Woven tools it may use, saved in the same write;
  /// nil follows the defaults for new chats. `parent`: the chat session whose
  /// subagent it is, and whether it wakes that session (`Subagents`).
  package func create(runtime kind: RuntimeKind, title: String, folderID: String?, directory chosen: String? = nil,
                      byPerson: Bool = false, asked: SessionChoices = SessionChoices(),
                      tools: Set<ToolGroup>? = nil, parent: (id: String, wakes: Bool)? = nil, independent: Bool = false,
                      scheduleID: String? = nil) async throws -> Session {
    guard runtimes[kind] != nil else { throw ProtocolError(.badRequest, "This machine has no \(kind.rawValue) runtime.") }
    let id = UUID().uuidString.lowercased()
    let directory: String
    if let folderID, let folder = try await library.folder(folderID), folder.machineID != library.machineID {
      throw ProtocolError(.notOwner, "That folder is on another machine.", machineID: folder.machineID)
    }
    if let chosen, !chosen.isEmpty {
      directory = chosen
    } else if let folderID {
      guard let folder = try await library.folder(folderID) else { throw ProtocolError(.notFound, "No folder \(folderID).") }
      guard folder.machineID == library.machineID else {
        throw ProtocolError(.notOwner, "That folder is on another machine.", machineID: folder.machineID)
      }
      directory = folder.path
    } else {
      let url = scratch.appendingPathComponent(id, isDirectory: true)
      try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
      directory = url.path
    }
    let (newSession, used) = await newChoices(kind, model: asked.model)
    var choices = newSession
    if let thinking = asked.thinking { choices.thinking = thinking }
    if let permission = asked.permission { choices.permission = permission }
    let session = try await library.createSession(id: id, runtime: kind, title: title, folderID: folderID, directory: directory,
                                                  model: choices.model, thinking: choices.thinking, permission: choices.permission, speed: asked.speed,
                                                  tools: tools, parentID: parent?.id, independent: independent,
                                                  wakesParent: parent?.wakes ?? false, scheduleID: scheduleID)
    if byPerson {
      createdByPerson.insert(id)
      await configurations.record(kind, asked.model == nil ? used : await newChoices(kind).used)
    }
    // Started without waiting for it: the session's lane is free while its
    // runtime opens, and whatever needs the runtime meanwhile waits for this
    // same opening. A runtime that cannot start yet still leaves a session
    // to send to later.
    if let host = try? await host(for: id) { Task { _ = try? await host.configure(SessionChoices()) } }
    return try await library.session(id) ?? session
  }

  /// Creates a session on this machine as `create` does, with `given` asked
  /// as `named` names them and checked once its runtime is open (`choose`),
  /// and `tools`, the groups of Woven tools it may use (nil follows the
  /// defaults for new chats), and `parent` as `create` has it; then `first`
  /// says its first message. A level
  /// left to the defaults is the one a new chat with the model it runs would
  /// take. `byPerson`: the person started it, so the choices of theirs that
  /// took are what the runtime was last used with, once the message went.
  /// `created` hears of the session as soon as it exists. A refused choice
  /// or a failed `first` throws `SessionNotStarted`, after removing the
  /// session while nothing was said in it. Returns it with what it runs
  /// with, as its runtime said; nil while the runtime cannot start.
  /// `worktree`: it works in a new worktree of its folder's git repository
  /// (`CodeMove.worktree`), removed with it when it is removed here.
  package nonisolated func start(runtime kind: RuntimeKind, title: String, folderID: String?, given: SessionChoices,
                         tools: Set<ToolGroup>? = nil, byPerson: Bool = false, parent: (id: String, wakes: Bool)? = nil, independent: Bool = false,
                         worktree: Bool = false,
                         created: @Sendable (Session) -> Void = { _ in },
                         first: @Sendable (SessionHost) async throws -> Void) async throws
    -> (session: Session, shown: SessionConfiguration?) {
    // Resolve the defaults while Git fetches and checks out the branch.
    async let defaults = newSessionChoices(kind)
    let made = worktree ? try await newWorktree(in: folderID) : nil
    let asked = named(given, kind: kind, current: await defaults.model)
    let session: Session
    do {
      session = try await create(runtime: kind, title: title, folderID: folderID, directory: made?.directory,
                                 byPerson: byPerson, asked: asked, tools: tools, parent: parent, independent: independent)
    } catch {
      await made?.remove()
      throw error
    }
    created(session)
    var shown: SessionConfiguration?
    var refused = false
    do {
      let host = try await host(for: session.id)
      if given.isEmpty {
        // A runtime that cannot start yet still leaves a session to send to later.
        shown = try? await host.configure(SessionChoices())
      } else {
        refused = true
        shown = try await choose(given, kind: kind, host: host,
                                 inheriting: given.thinking != nil ? nil : newChatLevel(kind)).shown
        refused = false
      }
      try await first(host)
      // A runtime that opened only for the first message says now what it runs with.
      if shown == nil { shown = try? await host.configure(SessionChoices()) }
      if byPerson, let shown, !given.isEmpty { await host.chosenByPerson(asked, as: shown) }
    } catch {
      // Removed only while nothing was said in it, in one write: another caller may have found it meanwhile.
      let removed = try await library.deleteSessionIfEmpty(session.id)
      if removed {
        await close(session.id)
        await made?.remove()
      }
      throw SessionNotStarted(reason: describe(error), refused: refused, kept: removed ? nil : session.id)
    }
    return (try await library.session(session.id) ?? session, shown)
  }

  /// A new worktree of the git repository of `folderID`, a folder of this machine.
  private nonisolated func newWorktree(in folderID: String?) async throws -> CodeMove.NewWorktree {
    guard let folderID, let folder = try await library.folder(folderID) else {
      throw ProtocolError(.badRequest, "A new worktree needs a project folder.")
    }
    guard folder.machineID == library.machineID else {
      throw ProtocolError(.notOwner, "That folder is on another machine.", machineID: folder.machineID)
    }
    do {
      guard let code else { throw ProtocolError(.badRequest, "This device cannot make a worktree.") }
      return try await code.worktree(of: folder.path, worktrees: worktrees)
    } catch let failure as CodeMove.Failure {
      throw ProtocolError(.failed, failure.description)
    }
  }

  /// What a new session with `kind` starts with when nothing is asked for.
  /// With `model`, what one with that model starts with.
  package func newSessionChoices(_ kind: RuntimeKind, model: String? = nil) async -> RuntimeChoices {
    await newChoices(kind, model: model).choices
  }

  /// What a new session with `kind` starts with (`RuntimeChoices.newSession`),
  /// and so what it was last used with once the person has started one: a
  /// choice left to the runtime keeps the last one. A last model this
  /// machine's runtime has said it lacks, or for a runtime whose models are
  /// the machine's own, one it has not offered here, is left to the runtime,
  /// with its thinking level; so is a last permission mode it lacks, and a
  /// last thinking level the model does not offer. `model`: the model asked
  /// for in place of the defaults' and the last one, with the level that
  /// goes with it.
  private func newChoices(_ kind: RuntimeKind, model asked: String? = nil) async -> (choices: RuntimeChoices, used: RuntimeChoices) {
    let machineDefaults = try? await library.setting(RuntimeChoices.defaultsSetting(kind, machineID: library.machineID))
    var machineChoices = RuntimeChoices(machineDefaults?.value)
    if let asked { machineChoices.model = asked }
    let defaults = try? await library.setting(RuntimeChoices.defaultsSetting(kind))
    let lastUsed = await configurations.lastChoices(kind)
    await configurations.refresh(kind)
    var last = lastUsed
    let here = configurations.own(kind)
    if let model = last.model {
      let models = here?.models ?? []
      let offered = models.contains { $0.id == model }
      if kind.modelsDependOnMachine ? !offered : (!models.isEmpty && !offered) {
        last.model = nil
        last.thinking = nil
      }
    }
    if let permission = last.permission, let modes = here?.permissionModes, !modes.isEmpty,
       !modes.contains(where: { $0.id == permission }) {
      last.permission = nil
    }
    let choices = RuntimeChoices.newSession(kind, machineDefaults: machineChoices,
                                            defaults: RuntimeChoices(defaults?.value), last: last,
                                            levels: { configurations.thinkingLevels(kind, model: $0) })
    let used = RuntimeChoices(model: choices.model ?? lastUsed.model,
                              thinking: choices.model == nil ? lastUsed.thinking : choices.thinking,
                              permission: choices.permission ?? lastUsed.permission)
    return (choices, used)
  }

  /// A linked device accepts commands on its own connection.
  private func ownerError(_ id: String) async -> ProtocolError {
    if await handOff?.reaches(id) == true {
      return ProtocolError(.notOwner, "This chat runs on another device.", machineID: id)
    }
    return await notOwner(id, "This session runs on another machine.", library: library)
  }

  /// The session's host when one is open. Never opens one.
  package func openHost(for sessionID: String) -> SessionHost? { hosts[sessionID] }

  /// The host of a session this machine owns. A session another machine
  /// owns has its live view there. A linked phone accepts single commands.
  package func host(for sessionID: String) async throws -> SessionHost {
    if let host = hosts[sessionID] { return host }
    await restoreHarnesses(sessionID)
    guard let session = try await library.session(sessionID) else {
      throw ProtocolError(.notFound, "No session \(sessionID).")
    }
    guard session.machineID == library.machineID else {
      throw await ownerError(session.machineID)
    }
    guard let runtime = runtimes[session.runtime] else {
      throw ProtocolError(.failed, "This machine has no \(session.runtime.rawValue) runtime.")
    }
    let gone = try await library.nativeSession(for: sessionID)?.gone == true
    let channelReplyConversations = try await library.channelReplyConversations(in: sessionID)
    if let host = hosts[sessionID] { return host }
    let host = SessionHost(sessionID: sessionID, library: library, runtime: runtime, gone: gone, board: board,
                           configurations: configurations, tools: runtimeTools(sessionID, runtime),
                           sessionTools: toolAccess == nil ? inProcessTools.current.map { SessionTools($0, sessionID: sessionID) } : nil,
                           firstMessages: firstMessages, historyTurns: historyTurns,
                           seedsLastUsed: createdByPerson.remove(sessionID) != nil,
                           channelReplyConversations: channelReplyConversations, subagents: subagentEvents,
                           pullRequests: pullRequestEvents)
    hosts[sessionID] = host
    return host
  }

  /// The Woven tools a session's runtime opens with: the session's own
  /// grant, or the runtime's, for one whose bridge serves all its sessions.
  /// Nil without Woven tools.
  private func runtimeTools(_ sessionID: String, _ runtime: any Runtime) -> (@Sendable () async -> ToolAccess?)? {
    guard let toolAccess else { return nil }
    let grant: ToolGrant = runtime.sharesToolBridge ? .runtime(runtime.kind) : .session(sessionID)
    // The MCP gateway's servers are read each time the runtime opens, so a change reaches the session's next opening.
    return { @Sendable () async -> ToolAccess? in await toolAccess(grant) }
  }

  /// A harness a chat switches to as the person's message goes
  /// (`SessionHost.send`), checked here, on the machine that owns the chat.
  package struct HarnessSwitch: Sendable {
    package let runtime: any Runtime
    package let tools: (@Sendable () async -> ToolAccess?)?
    /// What the chat runs with there when it has not run there before: what
    /// a new chat would, with the model picked, if one was.
    package let firstUse: RuntimeChoices
    /// What the person picked for it, over what it ran with there before.
    package let picked: SessionChoices
  }

  /// The switch of the chat `sessionID` to `kind`, with what the person
  /// picked for it, once this machine can run it there. A channel's chat stays
  /// with the channels, and a harness that is not installed or signed in here
  /// is refused with why.
  package func switching(_ sessionID: String, to kind: RuntimeKind, picked: SessionChoices) async throws -> HarnessSwitch {
    guard let session = try await library.session(sessionID) else { throw ProtocolError(.notFound, "No session \(sessionID).") }
    guard session.machineID == library.machineID else {
      throw await ownerError(session.machineID)
    }
    guard session.runtime != .channels, kind != .channels else { throw ProtocolError(.badRequest, "A channel's chat stays with the channels.") }
    guard let runtime = runtimes[kind] else { throw ProtocolError(.badRequest, missing(kind.rawValue)) }
    let status = await runtime.status()
    let device = await library.deviceName(library.machineID)
    guard status.isReady else {
      throw ProtocolError(.failed, "\(status.name) is not installed on \(device)." + (status.detail.map { " " + $0 } ?? ""))
    }
    guard status.signedIn != false else {
      throw ProtocolError(.failed, "\(status.name) is not signed in on \(device). Sign in to it in Settings, then send again.")
    }
    return HarnessSwitch(runtime: runtime, tools: runtimeTools(sessionID, runtime),
                         firstUse: await newSessionChoices(kind, model: picked.model), picked: picked)
  }

  /// What a switch of a chat this machine owns to `kind` would run with
  /// now, with `picked` (`SwitchChoices`).
  package func switchChoices(_ sessionID: String, to kind: RuntimeKind, picked: SessionChoices) async throws -> RuntimeChoices {
    guard let session = try await library.session(sessionID) else { throw ProtocolError(.notFound, "No session \(sessionID).") }
    guard session.machineID == library.machineID else {
      throw await ownerError(session.machineID)
    }
    let earlier = try await library.parkedNativeSession(sessionID, runtime: kind)?.choices
    return Self.switchChoices(earlier: earlier, firstUse: await newSessionChoices(kind, model: picked.model), picked: picked)
  }

  /// The choices a switch to a harness runs with: what the chat last ran
  /// with there while it can pick up its native session there (`earlier`),
  /// or else what a new chat with it takes, with the person's picks over
  /// either. A level belongs to its model.
  package static func switchChoices(earlier: RuntimeChoices?, firstUse: RuntimeChoices, picked: SessionChoices) -> RuntimeChoices {
    var choices = earlier ?? firstUse
    if let model = picked.model {
      if model != choices.model { choices.thinking = nil }
      choices.model = model
    }
    if let thinking = picked.thinking { choices.thinking = thinking }
    if let permission = picked.permission { choices.permission = permission }
    return choices
  }

  /// Moves a session this machine owns to `machineID`, into the folder
  /// `folderID` there or into no project. Moving within this machine
  /// changes where its runtime works; moving to another hands it to that
  /// machine (`handOff`), which owns it from then on. Either way it stays the
  /// same chat, writing to the same session in the library, and its runtime
  /// goes on in a new native session told where the conversation so far is
  /// saved and given it. When the chat works in a git repository, its git
  /// work comes along into the copy of that repository there (`CodeMove`);
  /// with none there, the move is refused with `cloneNeeded` unless `clone`
  /// says to clone the repository there first. Elsewhere it just moves.
  ///
  /// A running turn stops for the move. Within the chat's project, where a
  /// move goes from one of its devices to another, its agent goes on there at
  /// once; into another project, where a chat is filed for other reasons,
  /// it goes on as `keepGoing` says, and the move is refused with
  /// `keepGoingNeeded` until it is given. Both questions are asked before
  /// anything stops. `continuation` starts a turn there whether or not one
  /// ran, as an agent that moves itself asks. A chat with nothing said in it
  /// yet just moves, with nothing of its directory.
  package func move(_ sessionID: String, to machineID: String, folderID: String?, clone: Bool = false, keepGoing: Bool? = nil,
            historyOnly: Bool = false, continuation: String? = nil) async throws -> Session {
    guard let session = try await library.session(sessionID) else { throw ProtocolError(.notFound, "No session \(sessionID).") }
    guard session.machineID == library.machineID else {
      throw await ownerError(session.machineID)
    }
    guard session.runtime != .channels else { throw ProtocolError(.badRequest, "A channel's chat stays with the channels.") }
    if let folderID {
      guard let folder = try await library.folder(folderID) else { throw ProtocolError(.notFound, "No folder \(folderID).") }
      guard folder.machineID == machineID else { throw ProtocolError(.badRequest, "That folder is on another machine.") }
    }
    guard machineID != session.machineID || folderID != session.folderID else { return session }
    let host = try await host(for: sessionID)
    let library = library
    let said = try await library.hasItems(sessionID)
    let sameProject = try await projectID(of: session.folderID) == (try await projectID(of: folderID))
    // Whether it can go there at all, and the clone question, come before the keep-going question.
    try await checkMove(session, to: machineID, folderID: folderID, said: said, clone: clone)
    let toDevice = try await library.machine(machineID)?.platform.isDevice == true && machineID != library.machineID
    if !sameProject || toDevice, keepGoing == nil, await host.isRunning {
      let place = folderID == nil && machineID == library.machineID
        ? "once it is out of its project" : "in \(await placeName(machineID, folderID))"
      let change = toDevice && code != nil ? "Pi Durable will have the history. Working files stay here in \(session.directory). " : ""
      throw ProtocolError(.keepGoingNeeded, "\(change)The agent is working on this chat. Keep it going \(place)?")
    }
    if toDevice, !historyOnly, keepGoing == nil, said, await code?.gitDirectory(of: session.directory) != nil {
      let name = await library.deviceName(session.machineID)
      throw ProtocolError(.historyOnlyNeeded, "Move this chat’s history to Pi Durable? The checkout and any uncommitted work stay on \(name) in \(session.directory).")
    }
    let goesOn = keepGoing ?? sameProject
    let carriedOn: @Sendable (Bool) -> String? = { wasRunning in
      guard said else { return nil }
      return continuation ?? (wasRunning && goesOn ? Self.continueText : nil)
    }
    guard machineID != library.machineID else {
      let (moved, wasRunning) = try await host.move(resumes: goesOn) { _, _ in
        let placed = try await self.placeHere(sessionID, in: folderID, said: said, clone: clone)
        let moved = try await library.moveSession(sessionID, folderID: folderID, directory: placed.directory, note: placed.note)
        return (moved, placed.clause)
      }
      if let prompt = carriedOn(wasRunning) { Task { await host.continueHere(prompt) } }
      return moved
    }
    guard let handOff else { throw ProtocolError(.failed, "This server cannot hand chats to other machines.") }
    let (moved, _) = try await host.move(resumes: goesOn) { lastSequence, wasRunning in
      let directory = try await library.session(sessionID)?.directory ?? session.directory
      if toDevice {
        try await library.checkDeviceMove(sessionID)
        if self.code != nil, let current = try await library.session(sessionID) { try await library.rememberCheckout(current) }
      }
      let code = said && !toDevice ? try await self.pack(directory) : nil
      guard let stamp = try await library.row("sessions", id: sessionID)?.stamp else { throw ProtocolError(.notFound, "No session \(sessionID).") }
      let take = TakeSession(sessionID: sessionID, folderID: folderID, lastSequence: lastSequence, stamp: stamp, code: code, clone: clone,
                             continuation: carriedOn(wasRunning))
      let moved = try await handOff.take(take, machineID)
      guard moved.id == sessionID, moved.machineID == machineID, moved.folderID == folderID else {
        throw ProtocolError(.ownerUnreachable, "The destination did not confirm the chat’s new location.", machineID: machineID)
      }
      // The other machine owns it now, so nothing here may fail the move; sync settles the rest.
      try? await library.sessionMoved(moved)
      return (moved, nil)
    }
    if hosts[sessionID] === host { hosts[sessionID] = nil }
    return moved
  }

  /// Whether the chat `sessionID` can move there, as its agent asks, cloning
  /// its repository there if need be: `move`'s checks, before the person is asked.
  package func checkMove(_ sessionID: String, to machineID: String, folderID: String?) async throws {
    guard let session = try await library.session(sessionID) else { throw ProtocolError(.notFound, "No session \(sessionID).") }
    try await checkMove(session, to: machineID, folderID: folderID, said: try await library.hasItems(sessionID), clone: true)
  }

  /// Before anything of a move happens: a repository whose work the move packs
  /// is not in the middle of a merge or the like, and the new place can take
  /// the chat (`checkTake`), refused with `cloneNeeded` unless `clone`.
  private func checkMove(_ session: Session, to machineID: String, folderID: String?, said: Bool, clone: Bool) async throws {
    let toDevice = try await library.machine(machineID)?.platform.isDevice == true && machineID != library.machineID
    if toDevice {
      try await library.checkDeviceMove(session.id)
    }
    let repository = said && !toDevice ? await code?.repository(of: session.directory) : nil
    if repository != nil, await packs(session.directory, to: machineID, folderID: folderID) {
      do { try await code?.settled(session.directory) } catch let failure as CodeMove.Failure {
        throw ProtocolError(.failed, failure.description)
      }
    }
    let check = CheckTakeSession(runtime: toDevice ? .piDurable : session.runtime, folderID: folderID, repository: repository, clone: clone)
    if machineID == library.machineID {
      // Out of every project here, its code stays where it is.
      if folderID != nil { try await checkTake(check, fromElsewhere: false) }
    } else {
      guard let handOff else { throw ProtocolError(.failed, "This server cannot hand chats to other machines.") }
      try await handOff.check(check, machineID)
    }
  }

  /// Whether a move packs the work in `directory`: to another machine, or into
  /// a folder here of another repository; else its code stays where it is (`placeHere`).
  private func packs(_ directory: String, to machineID: String, folderID: String?) async -> Bool {
    guard machineID == library.machineID else { return true }
    guard let folderID, let folder = try? await library.folder(folderID) else { return false }
    guard let code, let from = await code.gitDirectory(of: directory) else { return false }
    return await code.gitDirectory(of: folder.path) != from
  }

  /// What a moved chat's agent is sent when nothing else was given.
  package static let continueText = "Continue where you left off."

  /// Whether this machine can take a chat (`CheckTakeSession`): its runtime
  /// runs here, the folder is here, and the folder (with none, the folder
  /// where this machine makes folders) has a copy of the chat's repository,
  /// or `clone` says to clone it there.
  package func checkTake(_ request: CheckTakeSession, fromElsewhere: Bool = true) async throws {
    guard runtimes[request.runtime] != nil, request.runtime != .channels else {
      throw ProtocolError(.badRequest, missing(request.runtime.rawValue))
    }
    if fromElsewhere, try await library.machine(library.machineID)?.platform.isDevice == true {
      try await checkDeviceRuntime()
    }
    let folder = try await folderHere(request.folderID)
    guard let repository = request.repository, !request.clone else { return }
    let into = folder?.path ?? foldersRoot.path
    if await code?.copy(of: repository, in: into) == nil {
      throw await cloneQuestion(folder, into: into, fromElsewhere: fromElsewhere)
    }
  }

  private func checkDeviceRuntime() async throws {
    guard let runtime = runtimes[.piDurable] else { throw ProtocolError(.badRequest, missing("Pi Durable")) }
    if await runtime.status().signedIn == false {
      throw ProtocolError(.refused, "Sign in to a model provider on the receiving device before moving this chat.")
    }
  }

  /// Takes a session another machine's server hands this one (`move`),
  /// into one of this machine's folders or none, once this library holds
  /// everything said in it so far, with its git work set up from `bundle`.
  /// The chat says it moved, and goes on when it is asked to. Only the
  /// machine that owns the chat (`owner`) hands it over, one take at a time,
  /// and only while nothing more was said in it there.
  package func take(_ request: TakeSession, bundle: URL?, from owner: String) async throws -> Session {
    guard taking.insert(request.sessionID).inserted else {
      throw ProtocolError(.failed, "This chat is already moving here.")
    }
    defer { taking.remove(request.sessionID) }
    guard let session = try await waitForSession(request.sessionID, through: request.lastSequence, stamp: request.stamp, ownedBy: owner) else {
      throw ProtocolError(.failed, "This machine has not received the whole chat yet. Try again in a moment.")
    }
    let toDevice = try await library.machine(library.machineID)?.platform.isDevice == true
    let fromDevice = try await library.machine(owner)?.platform.isDevice == true
    let mobile = toDevice || fromDevice
    let kind = mobile ? RuntimeKind.piDurable : session.runtime
    guard runtimes[kind] != nil, session.runtime != .channels else {
      throw ProtocolError(.badRequest, missing(kind.rawValue))
    }
    if toDevice { try await checkDeviceRuntime() }
    let choices = mobile ? await newSessionChoices(.piDurable) : nil
    _ = try await folderHere(request.folderID)
    var placed = try await place(request.sessionID, in: request.folderID, code: request.code, bundle: bundle,
                                 clone: request.clone, fromElsewhere: true)
    if mobile {
      var directory = placed.directory
      var context: String
      var clause = ", with the chat history and no working files. This chat now uses Pi Durable and this device’s settings"
      if toDevice && fromDevice {
        context = "The history came from another Apple device. Use this device’s Pi Durable settings. There is no shell or Git here."
      } else if toDevice {
        let previous = await library.deviceName(owner)
        context = "Pi Durable has the chat history. The working files stayed on \(previous) in \(session.directory). There is no shell or Git here."
      } else {
        context = "The chat came from an Apple device with its history. No working files came with it. Check the local workspace before continuing."
        if let previous = try await library.checkout(session.id, in: request.folderID), previous != directory {
          if await canReopenCheckout(previous, in: request.folderID == nil ? nil : directory) {
            directory = previous
            context += " This is the original checkout. Check its current branch and any local edits."
            clause += ". The original checkout is still here at \(previous)"
          } else {
            context += " The previous checkout here was \(previous). Verify its location before resuming work."
            clause += ". The previous checkout at \(previous) could not be verified"
          }
        }
      }
      if let missing = request.filesLeftBehind, !missing.isEmpty {
        let files = missing.joined(separator: ", ")
        clause += ". Files unavailable here: \(files)"
      }
      placed = Placement(directory: directory, note: Self.movedNote(directory, context), clause: clause)
    }
    // Setting up its code can take long enough for the other machine to give up and go on.
    let last = try await library.items(sessionID: request.sessionID, beforeSequence: .max, limit: 1).last?.sequence ?? 0
    guard try await library.session(request.sessionID)?.machineID == owner, last == request.lastSequence else {
      throw ProtocolError(.failed, "The chat went on on its machine while it moved. Move it again.")
    }
    if let stale = hosts.removeValue(forKey: request.sessionID) { await stale.end() }
    try Task.checkCancellation()
    let moved = try await library.moveSession(request.sessionID, folderID: request.folderID, directory: placed.directory,
                                              note: placed.note, piChoices: choices, from: owner)
    // It is this machine's chat now: what follows must not fail the handover.
    if let host = try? await host(for: request.sessionID) {
      try? await host.arrived(placed.clause)
      if let continuation = request.continuation { Task { await host.continueHere(continuation) } }
    }
    return (try? await library.session(request.sessionID)) ?? moved
  }

  /// Takes over a chat whose owner is not reachable (`TakeOverSession`), into
  /// one of this machine's folders or none, as the person asks, so they can go
  /// on with it here. It takes the chat as this library holds it: nothing of
  /// its working directory comes along, and the agent and the chat say so.
  /// The chat's timers, wake-ups and pull request links come with it. The
  /// owner, back, ends what it ran of it once sync brings the new owner
  /// (`closeTaken`), and what it saved meanwhile joins the transcript. While
  /// this machine reaches the owner, it is refused with `notOwner`, so the
  /// owner moves it as ever. A chat this machine owns just moves here.
  func takeOver(_ sessionID: String, folderID: String?) async throws -> Session {
    guard let session = try await library.session(sessionID) else { throw ProtocolError(.notFound, "No session \(sessionID).") }
    guard session.machineID != library.machineID else {
      return try await move(sessionID, to: library.machineID, folderID: folderID)
    }
    guard session.runtime != .channels else { throw ProtocolError(.badRequest, "A channel's chat stays with the channels.") }
    // Absence from the peer list cannot establish that a phone is idle.
    guard let machine = try await library.machine(session.machineID), !machine.platform.isDevice,
          try await library.machine(library.machineID)?.platform.isDevice != true else {
      throw ProtocolError(.badRequest, "Connect both devices and open Woven Matter to move this chat.")
    }
    guard runtimes[session.runtime] != nil else { throw ProtocolError(.badRequest, missing(session.runtime.rawValue)) }
    let owner = await library.deviceName(session.machineID)
    if await handOff?.reaches(session.machineID) == true {
      throw ProtocolError(.notOwner, "\(owner) is connected, so the chat moves from there.", machineID: session.machineID)
    }
    _ = try await folderHere(folderID)
    guard taking.insert(sessionID).inserted else { throw ProtocolError(.failed, "This chat is already moving here.") }
    defer { taking.remove(sessionID) }
    let said = try await library.hasItems(sessionID)
    let directory = try await directory(for: sessionID, in: folderID)
    let note = Self.movedNote(directory, "It was moved from \(owner), which was not connected, so nothing of its working "
      + "directory there came along: work there that was not pushed is still on \(owner).")
    if let stale = hosts.removeValue(forKey: sessionID) { await stale.end() }
    let moved = try await library.takeOverSession(sessionID, folderID: folderID, directory: directory, note: note)
    // It is this machine's chat now: what follows must not fail the move.
    if said, let host = try? await host(for: sessionID) {
      try? await host.arrived(" from \(owner), which was not connected, so nothing of its files there came along")
    }
    return (try? await library.session(sessionID)) ?? moved
  }

  /// The folder `folderID` of this machine; nil for none.
  private func folderHere(_ folderID: String?) async throws -> Folder? {
    guard let folderID else { return nil }
    guard let folder = try await library.folder(folderID) else { throw ProtocolError(.notFound, "No folder \(folderID).") }
    guard folder.machineID == library.machineID else { throw ProtocolError(.badRequest, "That folder is on another machine.") }
    return folder
  }

  /// The project a folder is in, through any join; nil for none.
  private func projectID(of folderID: String?) async throws -> String? {
    guard let folderID, let folder = try await library.folder(folderID) else { return nil }
    return try await library.project(folder.projectID)?.id ?? folder.projectID
  }

  /// "Website on Studio", "Website" on this machine, or "Studio" for no project there.
  private func placeName(_ machineID: String, _ folderID: String?) async -> String {
    let project = await projectName(of: folderID)
    guard machineID != library.machineID else { return project ?? "no project" }
    let device = await library.deviceName(machineID)
    return project.map { "\($0) on \(device)" } ?? device
  }

  private func projectName(of folderID: String?) async -> String? {
    guard let folderID, let folder = try? await library.folder(folderID) else { return nil }
    return try? await library.project(folder.projectID)?.name
  }

  /// The question a move into `folder` (or into no project, cloning into
  /// `into`) asks when the chat's repository is not there.
  private func cloneQuestion(_ folder: Folder?, into: String, fromElsewhere: Bool) async -> ProtocolError {
    let device = await library.deviceName(library.machineID)
    if let folder, let project = await projectName(of: folder.id) {
      let place = fromElsewhere ? "\(project) on \(device)" : project
      return ProtocolError(.cloneNeeded, "\(place) doesn't have this repository. Clone it there and move the chat?")
    }
    return ProtocolError(.cloneNeeded, "\(device) has no copy of this repository. Clone it into \(into) and move the chat?")
  }

  /// Where a moving chat works now, what its agent is told of the move, and
  /// what the chat's notice adds after where it moved (", with branch main").
  package struct Placement {
    package let directory: String
    package let note: String
    package let clause: String?
  }

  /// What a moved chat's new native session is told first: that it moved,
  /// where it works now, and, for a chat in a git repository, what of its
  /// code came along.
  private static func movedNote(_ directory: String, _ code: String? = nil) -> String {
    "This chat was just moved to another project or device, so this is a new session, working in \(directory)."
      + (code.map { " " + $0 } ?? "")
  }

  /// Only reopen a previously local checkout. A project's repository can
  /// be the folder itself or one of its direct children. Without a project
  /// there is no folder to match against the remembered checkout.
  private func canReopenCheckout(_ previous: String, in folder: String?) async -> Bool {
    guard let code, let git = await code.gitDirectory(of: previous), await code.checkout(of: previous) != nil else { return false }
    guard let folder else { return true }
    if await code.gitDirectory(of: folder) == git { return true }
    guard let repository = await code.repository(of: previous),
          let copy = await code.copy(of: repository, in: folder) else { return false }
    return await code.gitDirectory(of: copy) == git
  }

  /// The git work in `directory` (`CodeMove.pack`); nil outside a git repository.
  private func pack(_ directory: String) async throws -> CarriedCode? {
    do {
      return try await code?.pack(directory, library: library)
    } catch let failure as CodeMove.Failure {
      throw ProtocolError(.failed, failure.description)
    }
  }

  /// Where a chat moving within this machine works in `folderID`, or with
  /// none. Within the same repository its work is already there: in the
  /// same checkout, or in a worktree of it, which it keeps, as it does when
  /// it leaves every folder. Otherwise its work comes along (`place`).
  private func placeHere(_ sessionID: String, in folderID: String?, said: Bool, clone: Bool) async throws -> Placement {
    let directory = try await library.session(sessionID)?.directory ?? ""
    let folder = if let folderID { try await library.folder(folderID) } else { Folder?.none }
    guard said else {
      let directory = if let folder { folder.path } else { try await self.directory(for: sessionID, in: nil) }
      return Placement(directory: directory, note: "", clause: nil)
    }
    if let work = self.code, let repository = await work.gitDirectory(of: directory) {
      guard let folder else { return Placement(directory: directory, note: Self.movedNote(directory, "Its code is where it was."), clause: nil) }
      if await work.gitDirectory(of: folder.path) == repository {
        if await work.checkout(of: directory) == (await work.checkout(of: folder.path)) {
          return Placement(directory: folder.path, note: Self.movedNote(folder.path, "It is the same checkout as before."), clause: nil)
        }
        return Placement(directory: directory, note: Self.movedNote(directory, "Its code is where it was: this worktree of the folder's repository."),
                         clause: nil)
      }
    }
    let code = try await pack(directory)
    var bundle: URL?
    if let digest = code?.bundle { bundle = try await library.contentFile(digest) }
    return try await place(sessionID, in: folderID, code: code, bundle: bundle, clone: clone, fromElsewhere: false)
  }

  /// Where a moving chat works in `folderID` here, or with none. Outside a
  /// git repository (`code` nil) it just moves. In one, its git work is set
  /// up in the copy of that repository in the folder (with no folder, in
  /// the folder where this machine makes folders), which is cloned there
  /// first when there is none and `clone` says so, and the move is refused
  /// with `cloneNeeded` otherwise.
  private func place(_ sessionID: String, in folderID: String?, code: CarriedCode?, bundle: URL?, clone: Bool,
                     fromElsewhere: Bool) async throws -> Placement {
    let folder = if let folderID { try await library.folder(folderID) } else { Folder?.none }
    guard let code else {
      let directory = if let folder { folder.path } else { try await self.directory(for: sessionID, in: nil) }
      return Placement(directory: directory, note: Self.movedNote(directory), clause: nil)
    }
    guard let work = self.code else { throw ProtocolError(.failed, "This device cannot hold the chat's repository.") }
    let into = folder?.path ?? foldersRoot.path
    var cloned = false
    let landed: CodeMove.Landed
    do {
      do {
        landed = try await work.land(code, in: into, bundle: bundle, worktrees: worktrees)
      } catch is CodeMove.Mismatch {
        guard clone else { throw await cloneQuestion(folder, into: into, fromElsewhere: fromElsewhere) }
        landed = try await work.clone(code, into: into, bundle: bundle)
        cloned = true
      }
    } catch let failure as CodeMove.Failure {
      throw ProtocolError(.failed, failure.description)
    }
    let changed = code.snapshot != code.tip || code.staged != nil
    let on = if let branch = code.branch, !landed.detached { "branch \(branch)" }
      else if let branch = code.branch {
        "commit \(code.tip.prefix(8)) of branch \(branch), on no branch here since \(branch) is checked out elsewhere in this repository"
      } else { "commit \(code.tip.prefix(8))" }
    let top = landed.directory
    let note = "Its code came along: \(on)"
      + (changed ? ", with its uncommitted changes as they were" + (code.staged == nil ? "" : " (what was staged is still staged)") : "")
      + (cloned ? ", in a new clone of its repository." : landed.worktree ? ", in a new worktree of the repository in \(into)." : ".")
    let clause = if let branch = code.branch, !landed.detached { ", with branch \(branch)" + (changed ? " and its uncommitted changes" : "") }
      else { changed ? ", with its code and uncommitted changes" : ", with its code" }
    return Placement(directory: top, note: Self.movedNote(top, note), clause: clause)
  }

  /// The session, once this library holds it, owned by `owner`, and its
  /// items up to `sequence`, which sync brings from the machine handing it
  /// over; nil when they have not all come within half a minute.
  private func waitForSession(_ sessionID: String, through sequence: Int, stamp: String, ownedBy owner: String) async throws -> Session? {
    let changes = library.changes()
    let library = library
    @Sendable func arrived() async throws -> Session? {
      guard let received = try await library.row("sessions", id: sessionID)?.stamp, received >= stamp,
            let session = try await library.session(sessionID), session.machineID == owner else { return nil }
      let last = try await library.items(sessionID: sessionID, beforeSequence: .max, limit: 1).last?.sequence ?? 0
      return last >= sequence ? session : nil
    }
    if let session = try await arrived() { return session }
    return try await withThrowingTaskGroup(of: Session?.self) { group in
      group.addTask {
        for await _ in changes { if let session = try await arrived() { return session } }
        return nil
      }
      group.addTask {
        try await Task.sleep(for: .seconds(30))
        return try await arrived()
      }
      let first = try await group.next() ?? nil
      group.cancelAll()
      return first
    }
  }

  /// Where a session works in a folder of this machine, or with none, in a
  /// scratch directory of its own.
  private func directory(for sessionID: String, in folderID: String?) async throws -> String {
    if let folderID, let folder = try await library.folder(folderID) { return folder.path }
    let url = scratch.appendingPathComponent(sessionID, isDirectory: true)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url.path
  }

  /// Stops a session's process and forgets its host.
  package func close(_ sessionID: String) async {
    await hosts.removeValue(forKey: sessionID)?.stop()
  }

  package func closeAll() async {
    closing = true
    timer?.cancel()
    for read in discoveries.values.compactMap(\.reading) { read.cancel() }
    watcher?.cancel()
    let all = hosts.values
    hosts.removeAll()
    for host in all { await host.stop() }
  }

  /// Ends the host of a session another machine now owns: one whose
  /// handover finished there although this machine never heard (its reply
  /// was lost), so it runs nothing more here, and its timers and wake-ups
  /// go there (`sessionMoved`).
  private func closeTaken() async {
    for sessionID in hosts.keys {
      guard let session = try? await library.session(sessionID), session.machineID != library.machineID else { continue }
      await hosts.removeValue(forKey: sessionID)?.end()
      try? await library.sessionMoved(session)
    }
  }

  /// A chat this machine owns runs on its native session's harness. A row
  /// another machine wrote before a switch reached it names the harness the
  /// chat left, and replaces the row whole, so the harness is written again,
  /// with what the chat runs with there now, else a new chat's choices.
  private func restoreHarnesses(_ sessionID: String? = nil) async {
    for (id, kind) in (try? await library.sessionsOffTheirHarness(sessionID)) ?? [] {
      var choices = await newSessionChoices(kind)
      if let host = hosts[id], await host.runtimeKind == kind {
        let now = await host.inEffect()
        if now.running {
          choices = RuntimeChoices(model: now.configuration.model, thinking: now.configuration.thinking,
                                   permission: now.configuration.permission)
        }
      }
      try? await library.restoreRuntime(id, to: kind, choices: choices)
    }
  }

  private func closeDeleted() async {
    for sessionID in hosts.keys {
      if (try? await library.session(sessionID)) == nil {
        await hosts.removeValue(forKey: sessionID)?.end()
      }
    }
  }
}

/// One session on its owning server: keeps the runtime's process between
/// turns, streams what it reports to subscribers, and writes each finished
/// item once, in the same step that announces it. Every entry point runs one
/// at a time, in order, so a subscriber's snapshot and the events after it
/// never overlap or leave a gap.
package actor SessionHost {
  /// Events a subscriber may fall behind by before its subscription ends.
  package static let subscriberBuffer = 4096
  /// Goal turns in a row that do nothing before the goal stops continuing.
  package static let idleGoalTurnLimit = 3

  package let sessionID: String
  private let library: Library
  /// The harness the chat runs on: another once it switches (`switchHarness`).
  private var runtime: any Runtime
  private let board: RunBoard
  private let configurations: RuntimeConfigurations
  /// The Woven MCP and the gateway's servers as the runtime opens with them;
  /// nil without Woven tools.
  private var tools: (@Sendable () async -> ToolAccess?)?
  /// The core's catalog in this process, where the host offers no bridge.
  private let sessionTools: SessionTools?
  private var live: (any RuntimeSession)?
  private var retiredHandle: String?

  private var changesInFlight = 0
  /// The runtime while it opens, which everyone who needs it meanwhile
  /// waits for, so it opens once (`openLive`).
  private var opening: Opening?
  private var openings = 0
  /// Its manager has let it go (`stop`, `end`), so its runtime never starts
  /// again: nothing would stop it.
  private var closed = false
  private var generation = 0
  private var run: RunState
  private var inProgress: [LiveItem] = []
  private var assistantItemID: String?
  private var toolItemIDs: [String: String] = [:]
  private var prompts: [Prompt] = []
  private var secretWaiters: [String: SecretWaiter] = [:]
  private var tickets: [String: SecretTicket] = [:]

  private var secretResults: [String: (identity: SecretIdentity, result: [String: JSONValue])] = [:]
  /// Prompts this server asks itself (`ask`), with who waits for the answer.
  private var ownPrompts: [String: CheckedContinuation<PromptAnswer, Never>] = [:]
  /// A move the agent asked for and the person agreed to, once the turn ends.
  private var pendingMove: (@Sendable () async throws -> Void)?
  /// That move is under way: no goal turn starts meanwhile.
  private var moving = false
  /// What the runtime last reported.
  private var configuration = SessionConfiguration()
  /// Choices the runtime takes only as it starts, made during a turn: it
  /// starts again with them when the turn ends.
  private var pending = SessionChoices()
  /// The session's saved choices, which show while its runtime is not running.
  private var saved = SessionChoices()
  private var subscribers: [UUID: AsyncThrowingStream<SessionEvent, any Error>.Continuation] = [:]
  private var busy = false
  private var waiting: [CheckedContinuation<Void, Never>] = []
  /// The lane sends take, before the session's own one.
  private var sending = false
  private var sendsWaiting: [CheckedContinuation<Void, Never>] = []
  /// The last turn was interrupted, so a goal does not continue it. Only the
  /// person's own message clears it.
  private var interrupted = false
  /// Stops so far, so a steer can tell one came while the runtime answered.
  private var stops = 0
  /// Who stopped the running turn, when another session or a channel did.
  private var stoppedBy: String?
  /// The machine whose app the person sent the message the session's turn
  /// answers from, so the turn's browser calls use that Mac's window. A
  /// message from anyone else that starts a turn clears it; a goal's next
  /// turn keeps it. Live state: it is not saved.
  private(set) var sendingMachine: String?
  /// The turn running continues a goal, and whether it has said or done anything.
  private var goalTurn = false
  private var turnActed = false
  /// Stop was asked while the running turn ran, so it ends as stopped.
  private var stopAsked = false
  /// Counts the chat's moves, so a switch that let go of the lane while its
  /// harness opened knows one came meanwhile.
  private var moves = 0
  private var idleGoalTurns = 0
  /// The turn running is one the runtime started by itself; a goal neither
  /// counts it nor continues after it.
  private var runtimeTurn = false
  /// Output of a tool call in progress past `ToolOutput.limit`: its start,
  /// its latest end and how much fell between, by item.
  private var overflow: [String: (head: String, tail: String, omitted: Int)] = [:]
  /// Calls seen starting, which numbers each call's `ToolCallStart.order`.
  /// It need not outlive this host: two calls share a start's `after` only
  /// when nothing was saved between them, and a call saved after it
  /// started raises `after` for every later one, while one this host never
  /// saved is gone with it. So calls compared by `order` are always this
  /// host's.
  private var callsStarted = 0
  /// The sequence of the session's last saved item, read when the runtime
  /// opens and kept by each save, so a call's start needs no read.
  private var lastSequence: Int?
  /// The latest chat each channel wrote from, kept with the live session.
  private var channelReplyConversations: [String: ChannelConversation]
  private let firstMessages: FirstMessageHook?
  private let historyTurns: HistoryTurnHook?
  private let subagents: SubagentHook?
  private let pullRequests: PullRequestHook?
  /// What its runtime opens with may say what the runtime was last used with
  /// (`RuntimeConfigurations.seed`): only a session the person has just
  /// started, never one another session or a channel started or reopened later.
  private var seedsLastUsed: Bool
  /// The running turn gave its native session its message, and maybe what
  /// it missed (`native_sessions.handoff_pending`), and has not yet shown it
  /// took them, by saying something or by ending neither failed nor stopped.
  private var untaken = false
  /// The harness and model the running turn answers with, saved with its end.
  private var turnRan: RuntimeStamp?
  /// The running turn ends for a move after which its agent goes on.
  private var movesOn = false
  /// What the chat's last turn the person or an agent started ran with, read
  /// from the saved turns once (`lastRanRead`), so a change shows at the
  /// next turn (`modelChanged`).
  private var lastRan: RuntimeStamp?
  private var lastRanRead = false

  package init(sessionID: String, library: Library, runtime: any Runtime, gone: Bool, board: RunBoard,
               configurations: RuntimeConfigurations, tools: (@Sendable () async -> ToolAccess?)? = nil,
               sessionTools: SessionTools? = nil, firstMessages: FirstMessageHook? = nil,
               historyTurns: HistoryTurnHook? = nil, seedsLastUsed: Bool = true,
               channelReplyConversations: [String: ChannelConversation] = [:], subagents: SubagentHook? = nil,
               pullRequests: PullRequestHook? = nil) {
    self.sessionTools = sessionTools
    self.subagents = subagents
    self.pullRequests = pullRequests
    self.channelReplyConversations = channelReplyConversations
    self.seedsLastUsed = seedsLastUsed
    self.firstMessages = firstMessages
    self.historyTurns = historyTurns
    self.tools = tools
    self.sessionID = sessionID
    self.library = library
    self.runtime = runtime
    self.board = board
    self.configurations = configurations
    run = gone ? .nativeSessionGone : .idle
  }

  // MARK: Entry points

  package func subscribe() async throws -> (SessionSnapshot, AsyncThrowingStream<SessionEvent, any Error>) {
    await enter()
    defer { leave() }
    guard let session = try await library.session(sessionID) else { throw ProtocolError(.notFound, "No session \(sessionID).") }
    // The newest page, each finished turn's work in a block; older ones are paged in.
    let page = try await library.transcript(sessionID: sessionID, messages: SessionPage.messages)
    // Another machine may have said since what a runtime not yet run here offers.
    await configurations.refresh(runtime.kind)
    let (events, continuation) = AsyncThrowingStream<SessionEvent, any Error>.makeStream(
      bufferingPolicy: .bufferingOldest(Self.subscriberBuffer))
    let id = UUID()
    subscribers[id] = continuation
    continuation.onTermination = { [weak self] _ in Task { await self?.unsubscribe(id) } }
    configuration.goal = session.goal
    saved = SessionChoices(model: session.model, thinking: session.thinking, permission: session.permission, speed: session.speed)
    return (SessionSnapshot(session: session, page: page, inProgress: inProgress, run: run, prompts: prompts,
                            configuration: shown), events)
  }

  /// The configuration every view shows: the runtime's, with the person's
  /// pending choices over it. While the runtime is not running, the saved
  /// choices and the options it last reported (on this machine, else on any)
  /// stand in, so the choices can be changed before it starts. While it
  /// opens for the first time with no machine having reported them, there
  /// are none yet, and views are told so.
  private var shown: SessionConfiguration {
    var shown = configuration
    if live == nil {
      shown.model = shown.model ?? saved.model
      shown.thinking = shown.thinking ?? saved.thinking
      shown.permission = shown.permission ?? saved.permission
      shown.speed = shown.speed ?? saved.speed
      if let known = configurations.configuration(runtime.kind) {
        if shown.models.isEmpty { shown.models = known.models }
        if shown.thinkingLevels.isEmpty {
          shown.thinkingLevels = shown.model.flatMap { configurations.thinkingLevels(runtime.kind, model: $0) } ?? known.thinkingLevels
        }
        if shown.permissionModes.isEmpty { shown.permissionModes = known.permissionModes }
        if shown.commands.isEmpty { shown.commands = known.commands }
      } else if opening != nil {
        shown.awaitingOptions = true
      }
    }
    shown.model = pending.model ?? shown.model
    shown.thinking = pending.thinking ?? shown.thinking
    shown.permission = pending.permission ?? shown.permission
    shown.speed = pending.speed ?? shown.speed
    // Speeds are the model's, also one chosen while the runtime is not
    // running: those it last offered here, on this machine's sign-in.
    if live == nil, let model = shown.model {
      shown.speeds = configurations.speeds(runtime.kind, model: model) ?? (configuration.model == model ? configuration.speeds : [])
    }
    shown.runtime = runtime.kind
    return shown
  }

  /// The harness the chat runs on now.
  package var runtimeKind: RuntimeKind { runtime.kind }

  package func channelReplyConversation(for channelID: String) -> ChannelConversation? { channelReplyConversations[channelID] }

  /// `author` marks a message another session or a channel sent through the
  /// Woven MCP; the runtime is told who it is from. `delivered`, when set,
  /// is what the runtime is sent in place of `text`, which is what is saved.
  /// A message sent while a turn runs steers that turn; with `steers` false
  /// it is refused as busy instead.
  /// `goal` is the goal a turn toward it is for: it is not sent once that
  /// goal is no longer the session's.
  /// `fromMachine` is the machine whose app the person sent it from.
  /// With `saves` false, the message is not saved as one: something else
  /// in the chat stands for it. `record` is saved in its place, in the same
  /// step (a subagent's report). `isReport`: it is subagents' report, refused
  /// as busy while a question or approval waits, in Trash, and once the
  /// chat's newest turn was stopped.
  /// `switching`: the harness the person picked for this message, which the
  /// chat switches to first (`switchHarness`), only between turns: while a
  /// turn runs or waits for an answer it is refused as busy.
  /// Whatever the chat's native session missed goes first (`handover`).
  package func send(_ text: String, attachments: [Attachment], author: ItemAuthor? = nil, delivered override: String? = nil,
                    steers: Bool = true, goal: String? = nil, fromMachine: String? = nil, saves: Bool = true,
                    switching: SessionManager.HarnessSwitch? = nil, record: ItemContent? = nil, isReport: Bool = false) async throws {
    // Sends go one at a time, through their saves, while a steer frees the
    // lane for the runtime's reply.
    await enterSending()
    defer { leaveSending() }
    await enter()
    defer { leave() }
    let continuesGoal = author?.source == .goal
    // One the chat has made already, for an earlier message, is none.
    let change = switching.flatMap { $0.runtime.kind == runtime.kind ? nil : $0 }
    // Whether the message goes now.
    func goes() throws -> Bool {
      // A stop that came after the goal's next turn was queued holds.
      if continuesGoal && interrupted { return false }
      guard run != .nativeSessionGone else { throw Self.goneError }
      if change != nil, run == .running || !prompts.isEmpty {
        throw ProtocolError(.busy, "A turn is running. Send again once it ends to switch harness.")
      }
      guard run == .idle || steers else { throw ProtocolError(.busy, "A turn is already running.") }
      guard !isReport || prompts.isEmpty else { throw ProtocolError(.busy, "It waits for an answer.") }
      return true
    }
    guard try goes() else { return }
    // Nor does a report go to a chat in Trash, decided in the lane, as it goes.
    if isReport, try await library.session(sessionID)?.archived != false { throw ProtocolError(.busy, "It is in Trash.") }
    var files: [TurnAttachment] = []
    for attachment in attachments {
      guard let file = try await library.contentFile(attachment.digest) else {
        throw ProtocolError(.notFound, "\(attachment.name) is not on this machine. Put its content here first.")
      }
      files.append(TurnAttachment(name: attachment.name, mimeType: attachment.mimeType, size: attachment.size, file: file))
    }
    // New words from the person keep the chat where it is.
    if author == nil, saves { pendingMove = nil }
    // Whether this is the chat's first message, before a switch says anything in it.
    let emptyBefore = change == nil ? nil : (try? await library.hasItems(sessionID)) == false
    if let change {
      try await switchHarness(change)
    } else if run == .idle {
      await retireIfIdle()
    }
    if change == nil, live == nil, run == .idle {
      // A runtime that is not running can take seconds to open. The lane is
      // free meanwhile (`openLive`), so what was decided is decided again: a
      // turn the runtime started by itself as it opened is steered, say.
      _ = try await openLive(lettingGo: true)
      guard try goes() else { return }
      // A goal cleared or replaced meanwhile has nothing more to send toward it.
      if let goal, try await library.session(sessionID)?.goal != goal { return }
    }
    // A channel that started this session hears its last reply when the turn ends.
    let reportsToAuthor = if author?.channelID != nil, author?.otherChannelChat != true, override == nil,
      let session = try? await library.session(sessionID) {
      session.parentID != nil && session.wakesParent
    } else { false }
    let delivered = override ?? author.map { author in
      let thread = author.channelConversation.flatMap { conversation in
        conversation.threadTitle.map { " in its thread “\($0)” (conversation \(conversation.id))" }
      }
      let from = if let sessionID = author.sessionID {
        "the agent session “\(author.name)” (\(sessionID))"
      } else if let channelID = author.channelID {
        "the channel \(author.name) (id \(channelID))\(thread ?? "")"
      } else {
        "an agent outside Woven Matter"
      }
      let reply = if reportsToAuthor {
        " It started this session: your last reply reaches it as your report when your turn ends, so do not message it the result."
      } else if author.channelID != nil {
        thread == nil ? " Use `message_channel` to reply." : " `message_channel` replies to that thread by default."
      } else { "" }
      return "This message is from \(from), not the person.\(reply)\n\n" + text
    } ?? text
    // What it is told first of its subagents (that Stop stopped some), read
    // before the message is saved, and again once a turn ended as it came.
    // A slash command goes as it is, and the next message is told
    // (`untoldStops` passes over them).
    func subagentsNote() async -> String? { text.hasPrefix("/") ? nil : await subagents?.preamble(sessionID) }
    var told = await subagentsNote()
    if run == .running {
      if try await steer(Turn(text: told.map { $0 + "\n\n" + delivered } ?? delivered, attachments: files), saving: text,
                         attachments: attachments, author: author, fromMachine: fromMachine, record: record) {
        return
      }
      // The runtime's turn ended as the message came. Once that end is
      // through, the message starts the next turn.
      for _ in 0..<200 where run == .running {
        leave()
        try? await Task.sleep(for: .milliseconds(25))
        await enter()
      }
      if run == .nativeSessionGone { throw Self.goneError }
      guard run == .idle else { throw ProtocolError(.failed, "The runtime did not finish its turn.") }
      told = await subagentsNote()
    }
    // A report never starts a turn after a stopped one, nor after a turn
    // that ended, perhaps by Stop, as it came to steer it. Decided here, in
    // the lane that saves a turn's end, so a Stop just before it is seen.
    if isReport, (try? await library.stoppedLast(sessionID)) != false {
      throw ProtocolError(.busy, "Its newest turn was stopped.")
    }
    if author == nil {
      interrupted = false
      idleGoalTurns = 0
      sendingMachine = fromMachine
    } else if !continuesGoal {
      sendingMachine = nil
    }
    goalTurn = continuesGoal
    runtimeTurn = false
    turnActed = false
    stopAsked = false
    var empty = emptyBefore ?? false
    if emptyBefore == nil { empty = (try? await library.hasItems(sessionID)) == false }
    let first = author == nil && empty
    let live = try await openLive()
    // A command the runtime offers, such as `/compact`, goes as it is, by
    // the harness's own list, or the one it last reported here while a
    // session just opened has not said it yet; what the native session
    // missed waits for the next message.
    let word = text.hasPrefix("/") ? String(text.dropFirst().prefix { !$0.isWhitespace }) : nil
    let commands = shown.commands.isEmpty ? configurations.configuration(runtime.kind)?.commands ?? [] : shown.commands
    let isCommand = word.map { word in commands.contains { $0.name == word } } ?? false
    let handed = isCommand ? nil : try await handover()
    let note = handed?.note
    let turn = Turn(text: ([note, told].compactMap { $0 } + [delivered]).joined(separator: "\n\n"), attachments: files)
    let ran = stamp()
    await noteModelChange(to: ran)
    let before = lastSequence ?? 0
    // A slash command's turn leaves the native session as far behind as it
    // was, and so does one giving again what its last turn left.
    let start: Library.TurnStart = isCommand ? .asBefore : handed.map { $0.again ? .asBefore : .missed } ?? .message(after: before)
    if saves {
      // Saved with the turn's start, so a message saved is never one no turn gives.
      try await finish(record ?? .userMessage(text: text, attachments: attachments), id: UUID().uuidString.lowercased(),
                       author: author, beginningTurn: start)
    } else {
      try? await library.beginTurn(sessionID, giving: start)
    }
    untaken = !isCommand
    turnRan = ran
    setRun(.running)
    do {
      try await live.send(turn)
    } catch {
      await endTurn()
      throw ProtocolError(.failed, "The runtime did not take the turn: \(error)")
    }
    if first { firstMessages?.tell(sessionID, text) }
  }

  /// What a turn's native session is given before its message, if anything:
  /// what it missed (`native_sessions.seen`), as `conversationExcerpt` gives
  /// it, with why. A new one (a continued or moved chat's, or a harness's
  /// the chat has not run on) is given the conversation so far; one the chat
  /// left for another harness and picked up again, or whose last turn
  /// failed (or the server stopped) before it said anything, what was said
  /// since, without notices, the latter saying it is given again. One level with the chat, or that missed nothing worth
  /// a line, is given nothing. When what it missed cannot be read, the
  /// message does not go.
  private func handover() async throws -> (note: String, again: Bool)? {
    guard let native = try await library.nativeSession(for: sessionID), let after = native.seen else { return nil }
    let missed = try await missed(after: after)
    guard !missedLines(missed, after: after).isEmpty, let excerpt = conversationExcerpt(missed, after: after) else { return nil }
    let readable = if tools != nil { await WovenTools.enabledGroups(sessionID: sessionID, in: library).contains(.history) } else { false }
    // One that took part all along and missed only what its own last turn
    // left (it failed, or the server stopped, before it said anything):
    // no switch away since, and all of it read.
    let switchedAway = missed.contains { if case .notice(let notice) = $0.content { notice.kind == .harnessSwitched } else { false } }
    let again = !native.fresh && !switchedAway && missed.first.map { $0.sequence == after + 1 } ?? true
    let why = if again {
      "Your last turn ended before you answered (it failed, or the server stopped), so what was said from there is given again: "
        + "you may have some of it already."
    } else if !native.fresh {
      "This chat went on since you last took part in it."
    } else if let moved = native.moved {
      moved
    } else if native.continued {
      "Your earlier session for this chat was lost, so this is a new one."
    } else {
      "Until now \(await lastHarness().map(Self.harnessName) ?? "another harness") answered in this chat, which you have not taken part in yet."
    }
    let reading = readable
      ? "; read anything left out with the Woven tool `read_session` (sessionID \(sessionID)) when you need it."
      : ", but this chat's Woven tools for conversation history are turned off, so you cannot read more of it. "
        + "Ask the person for anything you need from it."
    let note = why + " The conversation so far is saved in Woven Matter as session \(sessionID)" + reading
      + (again ? "" : " It is context, not a new request.") + "\n\n" + excerpt
    return (note, again)
  }

  /// The items a native session missed after `after`: the newest 400, and
  /// for one with none, the person's first message when those start later.
  private func missed(after: Int) async throws -> [SessionItem] {
    let recent = try await library.items(sessionID: sessionID, beforeSequence: .max, limit: 400)
    var opening: [SessionItem] = []
    if after == 0, let first = recent.first?.sequence, first > 1 {
      opening = try await library.items(sessionID: sessionID, limit: 40).filter {
        if case .userMessage = $0.content { true } else { false }
      }.prefix(1).map { $0 }
    }
    return (opening + recent).filter { $0.sequence > after }
  }

  /// The harness, model and thinking level the chat runs with now.
  private func stamp() -> RuntimeStamp {
    configurations.stamp(runtime.kind, configuration, model: saved.model, thinking: saved.thinking)
  }

  /// Before a turn the person or an agent started, the chat says so when it
  /// runs with another model or thinking level than its last such turn on
  /// the same harness, with only what changed, however it was changed.
  private func noteModelChange(to now: RuntimeStamp) async {
    await readLastRan()
    let last = lastRan
    lastRan = now
    guard let last, last.runtime == now.runtime else { return }
    let model = last.model != now.model, thinking = last.thinking != now.thinking
    guard model || thinking else { return }
    func part(_ stamp: RuntimeStamp) -> RuntimeStamp {
      RuntimeStamp(runtime: stamp.runtime, model: model ? stamp.model : nil, modelName: model ? stamp.modelName : nil,
                   thinking: thinking ? stamp.thinking : nil, thinkingName: thinking ? stamp.thinkingName : nil)
    }
    let from = part(last), to = part(now)
    let text = "Changed " + (model ? "model" : "thinking level") + " from \(Self.describe(from)) to \(Self.describe(to))."
    try? await finish(.notice(Notice(kind: .modelChanged, text: text, from: from, to: to)), id: UUID().uuidString.lowercased())
  }

  private func readLastRan() async {
    guard !lastRanRead else { return }
    lastRanRead = true
    let recent = (try? await library.items(sessionID: sessionID, beforeSequence: .max, limit: 200)) ?? []
    lastRan = recent.reversed().lazy.compactMap { item -> RuntimeStamp? in
      if case .notice(let notice) = item.content, notice.kind == .turnEnded { notice.ran } else { nil }
    }.first
  }

  /// The harness the chat's last turn on another harness than its own ran on.
  private func lastHarness() async -> RuntimeKind? {
    let recent = (try? await library.items(sessionID: sessionID, beforeSequence: .max, limit: 400)) ?? []
    return recent.reversed().lazy.compactMap { item -> RuntimeKind? in
      guard case .notice(let notice) = item.content, notice.kind == .turnEnded, let ran = notice.ran?.runtime,
            ran != self.runtime.kind else { return nil }
      return ran
    }.first
  }

  /// "GPT-5 (high)", "high", or "Codex · GPT-5" with the harness.
  private static func describe(_ stamp: RuntimeStamp, harness: Bool = false) -> String {
    let model = stamp.modelName ?? stamp.model
    let thinking = stamp.thinkingName ?? stamp.thinking
    let named = [harness ? harnessName(stamp.runtime) : nil, model].compactMap { $0 }.joined(separator: " · ")
    guard let thinking else { return named.isEmpty ? "the default" : named }
    return named.isEmpty ? thinking : "\(named) (\(thinking))"
  }

  /// A harness as people know it: "Claude Code".
  package static func harnessName(_ kind: RuntimeKind) -> String { Harness.named(kind)?.displayName ?? kind.rawValue }

  /// Switches the chat to `change`'s harness, between turns, as the person's
  /// message goes. The harness opens first, with the lane free while it
  /// does, which can take seconds, so the chat can be opened meanwhile
  /// (other messages wait their turn to send); a chat that changed meanwhile
  /// (a turn its runtime started, a move, a stop) is refused, for the person
  /// to send again. It opens with the native session
  /// the chat left there and what it ran with there, or, the first time or
  /// when the runtime has lost that one, a new one with what a new chat
  /// would run with; the person's picks go over either. Until then nothing
  /// has changed, so a harness that cannot start leaves the chat as it was,
  /// saying so. Once it is open, the chat switches in one write, with the
  /// notice that says from what to what and what the new one is given; the
  /// live session of the harness it left stops, background commands with
  /// it (OpenCode's shared process goes on), and the message goes to the
  /// new one. Its tool groups follow the new harness's defaults unless the
  /// chat chose its own.
  private func switchHarness(_ change: SessionManager.HarnessSwitch) async throws {
    guard !closed else { throw Self.closedError }
    guard let session = try await library.session(sessionID) else { throw ProtocolError(.notFound, "No session \(sessionID).") }
    // One opening of the harness it leaves is not needed now.
    await abandonOpening()
    let target = change.runtime
    let parked = try await library.parkedNativeSession(sessionID, runtime: target.kind)
    let choices = SessionManager.switchChoices(earlier: parked?.choices, firstUse: change.firstUse, picked: change.picked)
    var start = RuntimeStart(sessionID: sessionID, directory: try await workingDirectory(session), nativeHandle: parked?.handle,
                             // A speed is the harness's own: the chat starts the other at its standard one,
                             // also where its earlier session there ran at another.
                             choices: SessionChoices(model: choices.model, thinking: choices.thinking, permission: choices.permission,
                                                     speed: SessionChoices.standardSpeed.id),
                             tools: await change.tools?())
    configurations.prepare(&start, for: target.kind)
    let left = runtime.kind, movesBefore = moves
    let name = Self.harnessName(target.kind)
    leave()
    var result: Result<any RuntimeSession, any Error>
    do {
      do {
        result = .success(try await Self.restore(target, start))
      } catch RuntimeError.nativeSessionGone where start.nativeHandle != nil {
        start.nativeHandle = nil
        result = .success(try await Self.restore(target, start))
      }
    } catch {
      result = .failure(error)
    }
    await enter()
    // An opening of the harness it leaves, begun meanwhile (a choice made
    // in another window), is not needed either; one already open stops below.
    await abandonOpening()
    let from = stamp()
    let opened: any RuntimeSession
    switch result {
    case .success(let session):
      opened = session
    case .failure(let error):
      guard !closed else { throw Self.closedError }
      let reason = "\(name) could not start: \(error)"
      let to = RuntimeStamp(runtime: target.kind, model: choices.model, thinking: choices.thinking)
      // Not in the middle of a turn its runtime started meanwhile.
      if run == .idle {
        try? await finish(.notice(Notice(kind: .harnessSwitched, text: reason, from: from, to: to,
                                         handoff: Notice.Handoff(strategy: parked == nil ? .full : .delta, failed: true))),
                          id: UUID().uuidString.lowercased())
      }
      throw ProtocolError(.failed, reason)
    }
    // A new native session that will not be used is left nowhere.
    func setAside() async { if opened.nativeHandle == parked?.handle { await opened.stop() } else { await target.discard(opened) } }
    // What was decided before the lane was let go is decided again.
    guard !closed, runtime.kind == left, moves == movesBefore, run == .idle, prompts.isEmpty else {
      await setAside()
      if closed { throw Self.closedError }
      if run == .nativeSessionGone { throw Self.goneError }
      throw ProtocolError(.busy, run == .running || !prompts.isEmpty
        ? "A turn started while \(name) opened. Send again once it ends to switch harness."
        : "The chat changed while \(name) opened. Send again.")
    }
    let resumed = parked != nil && opened.nativeHandle == parked?.handle
    let seen = resumed ? parked?.seen : nil
    let item: SessionItem
    do {
      let given = missedLines(try await missed(after: seen ?? 0), after: seen ?? 0)
      let to = configurations.stamp(target.kind, await opened.configuration, model: choices.model, thinking: choices.thinking)
      let notice = Notice(kind: .harnessSwitched, text: Self.switchedText(from: from, to: to, resumed: resumed, given: !given.isEmpty),
                          from: from, to: to,
                          handoff: Notice.Handoff(strategy: resumed ? .delta : .full, first: given.first?.item.sequence,
                                                  last: given.last?.item.sequence))
      item = try await library.switchRuntime(sessionID, to: target.kind, handle: opened.nativeHandle, seen: seen, choices: choices,
                                             notice: notice)
    } catch {
      await setAside()
      throw error
    }
    await shutDown()
    runtime = target
    tools = change.tools
    var fresh = SessionConfiguration()
    fresh.goal = configuration.goal
    configuration = fresh
    saved = SessionChoices(model: choices.model, thinking: choices.thinking, permission: choices.permission)
    // What a new chat on it starts with is the person's to say (`chosenByPerson`).
    seedsLastUsed = false
    lastSequence = item.sequence
    broadcast(.itemFinished(item))
    await takeLive(opened)
    await chosenByPerson(change.picked, as: shown)
  }

  /// "Switched from Claude Code · Opus 4.5 to Codex · GPT-5, in a new session given the conversation so far."
  private static func switchedText(from: RuntimeStamp, to: RuntimeStamp, resumed: Bool, given: Bool) -> String {
    let what = switch (resumed, given) {
    case (true, true): "which picks up its earlier session in this chat, given what was said since"
    case (true, false): "which picks up its earlier session in this chat"
    case (false, true): "in a new session given the conversation so far"
    case (false, false): "in a new session"
    }
    return "Switched from \(describe(from, harness: true)) to \(describe(to, harness: true)), \(what)."
  }

  /// Where the chat's runtime works; it exists.
  private func workingDirectory(_ session: Session) async throws -> String {
    var directory = session.directory
    if directory.isEmpty, let folderID = session.folderID { directory = try await library.folder(folderID)?.path ?? "" }
    guard !directory.isEmpty else { throw ProtocolError(.failed, "This session has no directory to work in.") }
    try? FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
    return directory
  }

  /// The person continues the chat after the runtime lost its native
  /// session. The session keeps its id, its machine and its transcript; the
  /// runtime opens a new native session for it, with its saved choices, and
  /// the chat says it was picked back up. A chat that has not lost its
  /// native session is left as it is.
  package func continueSession() async throws {
    await enter()
    defer { leave() }
    guard run == .nativeSessionGone else { return }
    try await library.continueNativeSession(sessionID)
    setRun(.idle)
    try await finish(.notice(Notice(kind: .nativeSessionContinued, text: Self.continuedText)), id: UUID().uuidString.lowercased())
  }

  /// A turn is running.
  package var isRunning: Bool { run == .running }

  /// Moves the chat: a running turn stops, as Stop does, its runtime stops,
  /// `relocate` (given the sequence of its last item and whether a turn was
  /// running) writes where it works now and returns it with what the chat's
  /// notice adds, and the next turn opens a new native session there. Moved
  /// within this machine, the chat says so; handed to another, every view
  /// here ends and finds it there. Returns it, and whether a turn was
  /// running. When the move fails after a running turn stopped, the agent
  /// goes on here if it would have gone on there (`resumes`), unless the
  /// other machine stopped answering and may have taken it.
  package func move(resumes: Bool,
            _ relocate: @Sendable (Int, Bool) async throws -> (Session, String?)) async throws -> (Session, Bool) {
    await enter()
    defer { leave() }
    guard !closed else { throw Self.closedError }
    // A move its agent asked for runs only while still pending and no turn runs.
    if Self.movesForAgent, pendingMove == nil || run == .running { throw MoveKept() }
    // The person's move comes before the one its agent asked for.
    pendingMove = nil
    moves += 1
    await abandonOpening()
    let wasRunning = run == .running
    await shutDown()
    if wasRunning {
      try? await finishOpenItems()
      try? await finish(.notice(Notice(kind: .interrupted, text: "This reply was stopped to move the chat.")),
                        id: UUID().uuidString.lowercased())
      // Its end says the agent goes on where the chat moves, so a parent
      // waits for the turn that goes on (`turnEnded`).
      movesOn = resumes
      await endTurn()
      movesOn = false
    }
    let moved: Session, clause: String?
    do {
      let last = try await library.items(sessionID: sessionID, beforeSequence: .max, limit: 1).last?.sequence ?? 0
      (moved, clause) = try await relocate(last, wasRunning)
    } catch {
      // Not when the other machine went quiet: it may have taken the chat (`closeTaken`).
      if wasRunning, resumes, (error as? ProtocolError)?.code != .ownerUnreachable {
        Task { await self.continueHere(SessionManager.continueText) }
      }
      throw error
    }
    guard moved.machineID != library.machineID else {
      try await settleMove(moved, clause: clause, fromElsewhere: false)
      return (moved, wasRunning)
    }
    closed = true
    tickets.removeAll()
    board.set(SessionRunState(sessionID: sessionID, run: .idle))
    for continuation in subscribers.values { continuation.finish() }
    subscribers.removeAll()
    return (moved, wasRunning)
  }

  /// The chat has just been handed to this machine (`SessionManager.take`).
  package func arrived(_ clause: String?) async throws {
    await enter()
    defer { leave() }
    guard let session = try await library.session(sessionID) else { return }
    try await settleMove(session, clause: clause, fromElsewhere: true)
  }

  /// A moved chat goes on from its new place: a lost native session no
  /// longer matters, the next turn is given the conversation so far, and the
  /// chat says where it moved, and with what of its code. A chat with
  /// nothing said in it yet just starts there.
  private func settleMove(_ session: Session, clause: String?, fromElsewhere: Bool) async throws {
    let continued = try await library.nativeSession(for: sessionID)?.continued == true
    if run == .nativeSessionGone { setRun(.idle) }
    guard continued else { return }
    let text = await movedText(session, clause: clause, fromElsewhere: fromElsewhere)
    try await finish(.notice(Notice(kind: .sessionMoved, text: text)), id: UUID().uuidString.lowercased())
  }

  /// "Moved to Website on Studio, with branch main.", with what that means for the agent.
  private func movedText(_ session: Session, clause: String?, fromElsewhere: Bool) async -> String {
    let folder = if let folderID = session.folderID { try? await library.folder(folderID) } else { Folder?.none }
    let project = if let folder { try? await library.project(folder.projectID)?.name } else { String?.none }
    let device = await library.deviceName(session.machineID)
    let place = switch (project, fromElsewhere) {
    case (let project?, true): "Moved to \(project) on \(device)"
    case (let project?, false): "Moved to \(project)"
    case (nil, true): "Moved to \(device)"
    case (nil, false): "Moved out of its project"
    }
    return place + (clause ?? "") + ". " + Self.movedCacheText
  }

  /// A moved chat's agent goes on at once: `prompt` starts a turn, given the
  /// conversation so far before it, and is not saved as a message: the
  /// chat's notice that it moved stands for it.
  package func continueHere(_ prompt: String) async {
    do {
      try await send(prompt, attachments: [], delivered: prompt, steers: false, saves: false)
    } catch {
      await enter()
      defer { leave() }
      guard !closed else { return }
      let reason = (error as? ProtocolError)?.message ?? "\(error)"
      try? await finish(.notice(Notice(kind: .failure, text: "The agent did not go on by itself: \(reason)")),
                        id: UUID().uuidString.lowercased())
    }
  }

  /// Each tool invocation waits less than the transport timeout. The card
  /// survives a pending result so a retry joins it without asking twice.
  package func requestSecret(card: SecretCard, destination: any SecretDelivery, timeout: Int,
                     retryKey: String?, wait: Duration = .seconds(40)) async throws -> [String: JSONValue] {
    await enter()
    guard run == .running, !stopAsked, !closed, !Task.isCancelled else {
      leave()
      return ["status": .string("cancelled")]
    }
    let key = retryKey ?? UUID().uuidString
    let identity = SecretIdentity(card: card, target: destination.target)
    let id: String
    if let previous = secretResults[key] {
      leave()
      guard previous.identity == identity else { throw ToolFailure("Retry with the original request.") }
      return previous.result
    } else if let pending = secretWaiters.first(where: { $0.value.retryKey == key }) {
      guard pending.value.identity == identity else {
        leave()
        throw ToolFailure("A different request already uses that retry key.")
      }
      id = pending.key
    } else {
      id = UUID().uuidString
      var prompt = Prompt(id: id, kind: .approval,
                          text: "Use the private card in this chat on an updated app. Never paste a credential into chat.")
      prompt.secret = card
      let timer = Task { [weak self] in
        do { try await Task.sleep(for: .milliseconds(timeout)) } catch { return }
        await self?.cancelSecret(id, status: "timed_out")
      }
      secretWaiters[id] = SecretWaiter(identity: identity, destination: destination, timer: timer, retryKey: key)
      prompts.append(prompt)
      broadcast(.awaiting(prompt))
      post()
      subagents?.promptOpened(sessionID, prompt)
    }
    let callID = UUID()
    return await withTaskCancellationHandler {
      await withCheckedContinuation { continuation in
        let deadline = Task { [weak self] in
          do { try await Task.sleep(for: wait) } catch { return }
          await self?.detachSecretCall(id, callID: callID, cancelled: false)
        }
        secretWaiters[id]?.calls[callID] = SecretCall(continuation: continuation, deadline: deadline)
        leave()
      }
    } onCancel: {
      Task { await self.detachSecretCall(id, callID: callID, cancelled: true) }
    }
  }

  private func detachSecretCall(_ id: String, callID: UUID, cancelled: Bool) async {
    await enter()
    defer { leave() }
    guard let key = secretWaiters[id]?.retryKey,
          let call = secretWaiters[id]?.calls.removeValue(forKey: callID) else { return }
    call.finish(["status": .string(cancelled ? "cancelled" : "pending"), "clientRequestId": .string(key)])
    if cancelled, secretWaiters[id]?.calls.isEmpty == true {
      finishSecret(id, ["status": .string("cancelled")])
    }
  }

  private func cancelSecret(_ id: String, status: String) async {
    await enter()
    defer { leave() }
    finishSecret(id, ["status": .string(status)])
  }

  private func finishSecret(_ id: String, _ result: [String: JSONValue]) {
    guard let waiter = secretWaiters.removeValue(forKey: id) else { return }
    waiter.timer.cancel()
    resolvePrompt(id)
    secretResults[waiter.retryKey] = (waiter.identity, result)
    for call in waiter.calls.values { call.finish(result) }
  }

  package func submitSecret(_ request: SubmitSecret, local: Bool) async throws {
    await enter()
    defer { leave() }
    guard let waiter = secretWaiters[request.promptID], request.sessionID == sessionID else {
      throw ProtocolError(.notFound, "This request has closed.")
    }
    let fields = waiter.identity.card.fields
    let values = request.values.filter { !$0.value.isEmpty }
    guard !values.isEmpty, Set(values.keys).isSubset(of: Set(fields.map(\.name))),
          fields.allSatisfy({ $0.optional || values[$0.name] != nil }),
          values.values.allSatisfy({ $0.utf8.count <= 65536 && !$0.contains("\0") }) else {
      throw ProtocolError(.badRequest, "Check the requested fields.")
    }
    var result: [String: JSONValue] = ["status": .string("saved")]
    if waiter.destination.localOnly && !local {
      throw ProtocolError(.refused, "Approve gateway changes on the owning Mac.")
    }
    let delivery: [String: JSONValue]?
    do { delivery = try waiter.destination.deliverFiles(values) }
    catch { throw ProtocolError(.failed, "Could not save the private files.") }
    if let delivery {
      result.merge(delivery) { _, value in value }
    } else {
      guard let value = values["value"] else { throw ProtocolError(.badRequest, "Missing secret.") }
      let ref = UUID().uuidString
      let expires = ContinuousClock.now.advanced(by: .seconds(86400))
      tickets[ref] = SecretTicket(destination: waiter.destination, value: value, expires: expires)
      Task { [weak self] in
        try? await Task.sleep(until: expires, clock: .continuous)
        await self?.expireSecret(ref)
      }
      result["secretRef"] = .string(ref)
    }
    finishSecret(request.promptID, result)
  }

  private func expireSecret(_ ref: String) { tickets[ref] = nil }

  package func useSecret(_ ref: String) async throws {
    guard let ticket = tickets.removeValue(forKey: ref), ticket.expires > .now, !closed else {
      throw ToolFailure("This secret is unavailable or already used.")
    }
    try await ticket.destination.apply(ticket.value)
  }

  /// Asks the person, in the running turn, as a runtime's own prompts do,
  /// and waits for the answer; declined when the turn ends first, and nil
  /// when no turn runs to ask in.
  package func ask(_ prompt: Prompt) async -> PromptAnswer? {
    await enter()
    guard run == .running else {
      leave()
      return nil
    }
    return await withCheckedContinuation { answer in
      ownPrompts[prompt.id] = answer
      prompts.append(prompt)
      broadcast(.awaiting(prompt))
      post()
      subagents?.promptOpened(sessionID, Self.forManager(prompt))
      leave()
    }
  }

  /// Woven asks it itself (`ask`), rather than the runtime.
  func asksItself(_ promptID: String) -> Bool { ownPrompts[promptID] != nil }

  /// Its open prompts as the session that started it sees them (`forManager`).
  var openPromptsForManager: [Prompt] { prompts.map { ownPrompts[$0.id] == nil ? $0 : Self.forManager($0) } }

  /// Woven's own approval, such as a move, is the person's: it offers a
  /// manager nothing to allow once.
  private static func forManager(_ prompt: Prompt) -> Prompt {
    var told = prompt
    told.options = prompt.options.map { PromptOption(id: $0.id, name: $0.name, detail: $0.detail) }
    return told
  }

  /// Moves the chat (`body`) once the running turn ends, as its agent asked
  /// and the person agreed. A message from the person meanwhile keeps it here.
  package func moveAfterTurn(_ body: @escaping @Sendable () async throws -> Void) async {
    await enter()
    defer { leave() }
    pendingMove = body
    guard run == .running else {
      moving = true
      Task { await self.runMove(body) }
      return
    }
  }

  private func runMove(_ body: @Sendable () async throws -> Void) async {
    do {
      try await Self.$movesForAgent.withValue(true) { try await body() }
      moving = false
    } catch {
      await enter()
      defer { leave() }
      pendingMove = nil
      moving = false
      guard !closed, !(error is MoveKept) else { return }
      let reason = (error as? ProtocolError)?.message ?? "\(error)"
      try? await finish(.notice(Notice(kind: .failure, text: "The chat did not move: \(reason)")), id: UUID().uuidString.lowercased())
      // Not when the other machine went quiet: it may have taken the chat (`closeTaken`).
      if (error as? ProtocolError)?.code != .ownerUnreachable { await continueGoal() }
    }
  }

  /// Set while a move runs that the chat's agent asked for (`runMove`).
  @TaskLocal package static var movesForAgent = false

  /// A move the agent asked for, kept here by the person's message, Stop or
  /// a turn that started before it could run.
  private struct MoveKept: Error {}

  /// Hands the running turn a message, then saves it where it came: after
  /// the reply so far, which is finished as its own item, and before what
  /// the turn says next. Nothing is saved unless the runtime took it.
  /// Returns false when the runtime's turn had already ended.
  /// The lane is free while the runtime answers: the turn may meanwhile
  /// need it for a Woven tool (`publish`, `goalMet`), Stop needs it, and its
  /// output so far comes through and is saved first.
  private func steer(_ turn: Turn, saving text: String, attachments: [Attachment], author: ItemAuthor?,
                     fromMachine: String?, record: ItemContent? = nil) async throws -> Bool {
    guard let live else { return false }
    let stopsBefore = stops
    leave()
    let reply: Result<Bool, any Error>
    do {
      reply = .success(try await live.steer(turn))
    } catch {
      reply = .failure(error)
    }
    await enter()
    switch reply {
    case .success(true): break
    case .success(false): return false
    case .failure(let error): throw ProtocolError(.failed, "The runtime did not take the message: \(error)")
    }
    // What stands for the message (a report) is saved only inside its turn.
    // Once the turn ended meanwhile, perhaps by Stop, it waits for its sender
    // to try again from what that end saved.
    if record != nil, run != .running { throw ProtocolError(.busy, "The turn ended as the report came.") }
    // A stop that came while the runtime answered holds.
    if author == nil && stops == stopsBefore {
      // The person's message makes the turn theirs, and a paused goal resumes.
      interrupted = false
      idleGoalTurns = 0
      goalTurn = false
      sendingMachine = fromMachine
    }
    await saving { try await self.finishAssistant() }
    try await finish(record ?? .userMessage(text: text, attachments: attachments), id: UUID().uuidString.lowercased(),
                     author: author)
    return true
  }

  /// Saves a notice the server writes into the chat where it came: after the
  /// text so far, which is finished as its own item, and before what a
  /// running turn says next (a subagent started, a result its parent read).
  package func record(_ notice: Notice, author: ItemAuthor? = nil) async throws {
    await enter()
    defer { leave() }
    guard !closed else { throw Self.closedError }
    await saving { try await self.finishAssistant() }
    try await finish(.notice(notice), id: UUID().uuidString.lowercased(), author: author)
  }

  /// `record`, only in a running turn (a result the agent read in it), so
  /// nothing is saved past the turn's end. Returns whether it was saved.
  package func recordInTurn(_ notice: Notice, author: ItemAuthor? = nil) async throws -> Bool {
    await enter()
    defer { leave() }
    guard !closed, run == .running else { return false }
    await saving { try await self.finishAssistant() }
    try await finish(.notice(notice), id: UUID().uuidString.lowercased(), author: author)
    return true
  }

  /// The questions and approvals waiting now, oldest first.
  package var openPrompts: [Prompt] { prompts }

  /// No turn runs and nothing waits for an answer.
  package var isIdle: Bool { run == .idle && prompts.isEmpty }

  /// The agent said the goal is met: it is cleared, and the chat says so.
  package func goalMet(_ evidence: String) async throws {
    await enter()
    defer { leave() }
    guard let goal = try await library.session(sessionID)?.goal else { throw ProtocolError(.notFound, "This session has no goal.") }
    if let watched = try await library.pullRequestRows(sessionID: sessionID).first(where: \.watching) {
      throw ProtocolError(.refused, "You still watch \(watched.link.label). The goal is met once that is done, or after `unwatch_pull_request`.")
    }
    _ = try await library.updateSession(sessionID, goal: .some(nil))
    goalChanged(nil)
    let account = evidence.trimmingCharacters(in: .whitespacesAndNewlines)
    try await finish(.notice(Notice(kind: .goalMet, text: "Goal met: \(goal)" + (account.isEmpty ? "" : "\n\n" + account))),
                     id: UUID().uuidString.lowercased())
  }

  /// Saves a visual reply the agent published (`render_html`) where it came:
  /// after the text so far, which is finished as its own item, and before what
  /// the turn says next. Its content is already in the content store.
  package func publish(_ reply: VisualReply) async throws {
    await enter()
    defer { leave() }
    turnActed = true
    await saving { try await self.finishAssistant() }
    try await finish(.visualReply(reply), id: UUID().uuidString.lowercased())
  }

  /// Saves a file the agent handed the person (`send_file`) as its message,
  /// with the caption as its text, where it came: after the text so far, which
  /// is finished as its own item, and before what the turn says next. Its
  /// content is already in the content store.
  package func hand(_ attachment: Attachment, caption: String) async throws {
    await enter()
    defer { leave() }
    turnActed = true
    await saving { try await self.finishAssistant() }
    try await finish(.assistantMessage(text: caption, attachments: [attachment]), id: UUID().uuidString.lowercased())
  }

  /// When a turn ends and the session still has a goal, the next turn asks
  /// the runtime to continue toward it. Not after an interruption or a failed
  /// turn, nor while a question waits or after the person dismissed one; the
  /// person's next message resumes it. While its subagents work for it, or
  /// their report is due, it waits: the report's turn continues the goal.
  /// It never steers: a turn the person started meanwhile continues the goal
  /// when it ends.
  private func continueGoal() async {
    // A move the person agreed to goes first; the chat goes on where it lands.
    guard run == .idle, prompts.isEmpty, !interrupted, !moving,
          let goal = try? await library.session(sessionID)?.goal, !goal.isEmpty else { return }
    if await subagents?.holdsGoal(sessionID) == true { return }
    // A pull request or run it watches wakes it with news, and that turn continues the goal.
    if (try? await library.pullRequestRows(sessionID: sessionID))?.contains(where: \.watching) == true { return }
    Task { [weak self] in
      try? await self?.send(Goals.continuedText, attachments: [], author: Goals.author, delivered: Goals.continuation(goal),
                            steers: false, goal: goal)
    }
  }

  /// A turn that news of a merged pull request started has ended, or a
  /// pull request it watched was closed: the chat settles, once no goal is
  /// left to work toward, unless that turn failed or was stopped.
  private func settleAfterPullRequests(settles: Bool) async {
    guard run == .idle else { return }
    let goal = (try? await library.session(sessionID))?.goal
    _ = try? await library.settleAfterPullRequests(sessionID, settles: settles && goal == nil)
  }

  /// Watches ended with no turn (a pull request closed, merged by the
  /// agent, or out of reach): an idle chat settles as news of them asks,
  /// and its goal goes on.
  package func pullRequestWatchesEnded() async {
    await settleAfterPullRequests(settles: true)
    await continueGoal()
  }

  /// Changes the session's choices, starting or resuming its runtime first,
  /// and replies with what is in effect, or with the runtime's refusal.
  /// The lane is free while the runtime opens (`openLive`), and during a
  /// turn while the runtime answers, as for a steer: the turn's output,
  /// Stop and messages go on meanwhile. With no choices it only starts the
  /// runtime, as for a new session.
  package func configure(_ choices: SessionChoices) async throws -> SessionConfiguration {
    try await change(choices).shown
  }

  /// `configure`, and whether a turn was running as the choices were given
  /// to the runtime: that turn may go on with what it started with.
  package func change(_ choices: SessionChoices) async throws -> (shown: SessionConfiguration, duringTurn: Bool) {
    await enter()
    defer { leave() }
    guard run != .nativeSessionGone else { throw Self.goneError }
    // Choices are for one harness: while the lane is free, the chat may switch to another.
    let kind = runtime.kind
    await retireIfIdle()
    let live = try await openLive(lettingGo: true, changing: choices)
    guard !choices.isEmpty else {
      await saveChoices()
      return (shown, run == .running)
    }
    guard runtime.kind == kind else { throw Self.switchedError }
    // A speed chosen now replaces the saved one, also one the model does not list.
    var choices = choices
    if choices.speed != nil {
      saved.speed = nil
    } else if choices.model != nil, let speed = saved.speed, !configuration.speeds.contains(where: { $0.id == speed }) {
      // A speed the previous model lacked may be available again.
      choices.speed = speed
    }
    guard run == .running else {
      try await apply(choices, to: live)
      await saveChoices()
      return (shown, false)
    }
    let current = generation
    changesInFlight += 1
    defer { changesInFlight -= 1 }
    leave()
    var reported: SessionConfiguration?
    var failure: (any Error)?
    do {
      reported = try await live.configure(choices)
    } catch RuntimeError.takenAtStart {
      // Taken below, by starting the runtime again.
    } catch {
      failure = error
    }
    await enter()
    guard runtime.kind == kind else { throw Self.switchedError }
    if let failure {
      await takeIn(live, current)
      throw failure
    }
    if let reported, generation == current {
      // A pending choice of the same setting is replaced, also by the value in effect.
      pending = SessionChoices(model: choices.model == nil ? pending.model : nil,
                               thinking: choices.thinking == nil ? pending.thinking : nil,
                               permission: choices.permission == nil ? pending.permission : nil,
                               speed: choices.speed == nil ? pending.speed : nil)
      adopt(reported)
      broadcast(.configuration(shown))
    } else {
      // It starts again with them: once the turn ends, or as it next starts.
      pending = pending.merging(choices)
      broadcast(.configuration(shown))
      if run != .running { await applyPending() }
    }
    await saveChoices()
    return (shown, true)
  }

  /// What the runtime runs with now, without the choices it takes only as
  /// it starts again, which are given apart.
  /// While it is not running, it says what the runtime starts with next.
  package func inEffect() async -> (configuration: SessionConfiguration, running: Bool, pending: SessionChoices) {
    guard live != nil else { return (shown, false, SessionChoices()) }
    var effective = shown
    effective.model = configuration.model
    effective.thinking = configuration.thinking
    effective.permission = configuration.permission
    effective.speed = configuration.speed
    return (effective, true, pending)
  }

  /// What the runtime runs with after a change it refused part of: a runtime
  /// applies each choice on its own, so the others may have taken.
  private func takeIn(_ live: any RuntimeSession, _ generation: Int? = nil) async {
    guard self.live != nil, generation == nil || generation == self.generation else { return }
    adopt(await live.configuration)
    await saveChoices()
  }

  /// Gives the runtime choices while no turn runs. A choice it takes only as
  /// it starts, such as Grok Build's permission mode, starts it again with
  /// the choice saved.
  private func apply(_ choices: SessionChoices, to live: any RuntimeSession) async throws {
    do {
      adopt(try await live.configure(choices))
    } catch RuntimeError.takenAtStart {
      pending = pending.merging(choices)
      await saveChoices()
      await shutDown()
      _ = try await openLive()
    } catch {
      await takeIn(live)
      throw error
    }
  }

  /// Starts the runtime again with the choices it takes only as it starts,
  /// made during the turn. Every view then shows what is in effect.
  private func applyPending() async {
    guard !pending.isEmpty, let live else { return }
    do {
      try await apply(pending, to: live)
      pending = SessionChoices()
    } catch {
      // Kept and saved: the runtime's next start takes them, or says why it cannot.
    }
    await saveChoices()
    broadcast(.configuration(shown))
  }

  package func answer(promptID: String, with answer: PromptAnswer) async throws {
    await enter()
    defer { leave() }
    if secretWaiters[promptID] != nil {
      guard case .declined = answer else { throw ProtocolError(.refused, "Use the private card.") }
      finishSecret(promptID, ["status": .string("declined")])
      return
    }
    if let waiting = ownPrompts.removeValue(forKey: promptID) {
      resolvePrompt(promptID)
      waiting.resume(returning: answer)
      return
    }
    guard let live, prompts.contains(where: { $0.id == promptID }) else {
      throw ProtocolError(.notFound, "Nothing is waiting for that answer.")
    }
    try await live.answer(promptID: promptID, with: answer)
    // A question or approval the person dismissed pauses a goal, as Stop
    // does: the agent must not go on to ask again by itself.
    if case .declined = answer { interrupted = true }
    resolvePrompt(promptID)
  }

  /// Stops the running turn, as Stop does. `stopper`, another session or a
  /// channel, is named in a notice once the turn has ended. Returns whether a
  /// turn was running.
  @discardableResult
  package func interrupt(by stopper: String? = nil) async throws -> Bool {
    await enter()
    defer { leave() }
    return try await interruptNow(by: stopper)
  }

  /// The session that started this one stops it: why is saved, then the
  /// running turn stops, in one hold of the lane, so the turn never ends
  /// between the two. While no turn runs, why is saved only when `idleToo`
  /// (its own subagents work for it). Returns whether a turn was running,
  /// or nil when nothing was saved.
  package func stopForParent(_ notice: Notice, idleToo: Bool) async throws -> Bool? {
    await enter()
    defer { leave() }
    guard !closed else { return nil }
    let running = run == .running
    guard running || idleToo else { return nil }
    await saving { try await self.finishAssistant() }
    try await finish(.notice(notice), id: UUID().uuidString.lowercased())
    if running { _ = try await interruptNow(by: nil) }
    return running
  }

  /// `interrupt`, with the lane held.
  private func interruptNow(by stopper: String?) async throws -> Bool {
    let running = run == .running
    interrupted = true
    // Stop keeps the chat where it is, as new words from the person do.
    pendingMove = nil
    stops += 1
    clearPrompts()
    if running { stopAsked = true }
    if running, let stopper { stoppedBy = stopper }
    try await live?.interrupt()
    return running
  }

  /// Stops the runtime's process; the next turn resumes the native session.
  /// A reply it cuts short is saved as far as it got, with a notice.
  package func stop() async {
    await enter()
    defer { leave() }
    closed = true
    tickets.removeAll()
    clearPrompts()
    pendingMove = nil
    await abandonOpening()
    let wasRunning = run == .running
    await shutDown()
    try? await finishOpenItems()
    if wasRunning {
      try? await finish(.notice(Notice(kind: .interrupted, text: "The session was stopped while this reply was being written.")),
                        id: UUID().uuidString.lowercased())
    }
    // As by Stop: its harness has the turn's message.
    await endTurn(taken: wasRunning)
  }

  /// The session was deleted: stop the process and end every subscription.
  package func end() async {
    await enter()
    defer { leave() }
    closed = true
    tickets.removeAll()
    clearPrompts()
    pendingMove = nil
    await abandonOpening()
    await shutDown()
    dropOpenItems()
    await endTurn()
    board.set(SessionRunState(sessionID: sessionID, run: .idle))
    for continuation in subscribers.values { continuation.finish() }
    subscribers.removeAll()
  }

  // MARK: Runtime events

  private func handle(_ event: RuntimeEvent, generation: Int) async {
    await enter()
    defer { leave() }
    guard generation == self.generation else { return }
    let output = switch event {
    case .text, .tool, .toolOutput, .prompt: true
    default: false
    }
    if output, run == .idle { await runtimeStarted() }
    await take(event)
    // Saying anything, the turn shows its native session took its message
    // and what it was handed, once that is shown.
    if output, untaken {
      untaken = false
      try? await library.turnTaken(sessionID)
    }
  }

  private func take(_ event: RuntimeEvent) async {
    switch event {
    case .text(let delta):
      turnActed = true
      let id: String
      if let current = assistantItemID {
        id = current
      } else {
        id = UUID().uuidString.lowercased()
        assistantItemID = id
        let item = LiveItem(id: id, content: .assistantMessage(text: ""))
        inProgress.append(item)
        broadcast(.itemStarted(item))
      }
      if let index = inProgress.firstIndex(where: { $0.id == id }), case .assistantMessage(let text, _) = inProgress[index].content {
        inProgress[index].content = .assistantMessage(text: text + delta)
      }
      broadcast(.text(itemID: id, delta: delta))
    case .messageFinished:
      await saving { try await self.finishAssistant() }
    case .tool(let callID, let reported, let finished):
      var call = VisualReplies.withoutVisualReply(reported)
      if call.kind != .thinking { turnActed = true }
      await saving { try await self.finishAssistant() }
      if let id = toolItemIDs[callID] {
        if let item = inProgress.first(where: { $0.id == id }), case .toolCall(let previous) = item.content {
          call = Self.updated(call, from: previous)
        }
        let whole = withOutput(call, of: id)
        if finished {
          toolItemIDs[callID] = nil
          await saving { try await self.finish(.toolCall(whole), id: id) }
        } else if let index = inProgress.firstIndex(where: { $0.id == id }) {
          inProgress[index].content = .toolCall(whole)
          broadcast(.toolActivity(itemID: id, call: call))
        }
      } else {
        let id = UUID().uuidString.lowercased()
        if finished {
          await saving { try await self.finish(.toolCall(call), id: id) }
        } else {
          // A call seen starting carries where it started; one that arrives
          // already finished has no start.
          if let lastSequence {
            callsStarted += 1
            call.start = ToolCallStart(after: lastSequence, order: callsStarted)
          }
          let item = LiveItem(id: id, content: .toolCall(call))
          toolItemIDs[callID] = id
          inProgress.append(item)
          broadcast(.itemStarted(item))
        }
      }
    case .toolOutput(let callID, let delta):
      guard let id = toolItemIDs[callID] else { return }
      appendOutput(delta, to: id)
    case .prompt(let prompt):
      guard prompt.secret == nil, secretWaiters[prompt.id] == nil else { return }
      prompts.append(prompt)
      broadcast(.awaiting(prompt))
      post()
      subagents?.promptOpened(sessionID, prompt)
    case .promptResolved(let id):
      if secretWaiters[id] == nil { resolvePrompt(id) }
    case .configuration(let configuration):
      // A change can already have returned its final configuration while
      // reports of the individual settings are still in the stream.
      guard let live, await live.configuration == configuration else { return }
      adopt(configuration)
      await saveChoices()
    case .turnFinished(let failure):
      await saving { try await self.finishOpenItems() }
      if let failure {
        await saving { try await self.finish(.notice(Notice(kind: .failure, text: failure)), id: UUID().uuidString.lowercased()) }
      }
      if let stopper = stoppedBy {
        stoppedBy = nil
        await saving { try await self.finish(.notice(Notice(kind: .interrupted, text: "Stopped by \(stopper).")),
                                             id: UUID().uuidString.lowercased()) }
      }
      // Neither a failed turn nor a stopped one did what news of its pull requests asked.
      let did = failure == nil && !stopAsked
      // A stopped turn's harness has its message, said or not.
      await endTurn(taken: failure == nil || stopAsked)
      // Before anything starts the next turn.
      await applyPending()
      await settleAfterPullRequests(settles: did)
      await retireIfIdle()
      if runtimeTurn {
        runtimeTurn = false
        return
      }
      guard failure == nil else { return }
      idleGoalTurns = goalTurn && !turnActed ? idleGoalTurns + 1 : 0
      if idleGoalTurns >= Self.idleGoalTurnLimit {
        idleGoalTurns = 0
        interrupted = true
        await saving { try await self.finish(.notice(Notice(kind: .interrupted, text: Self.idleGoalText)),
                                             id: UUID().uuidString.lowercased()) }
      } else {
        await continueGoal()
      }
    case .nativeSessionGone:
      await saving { try await self.finishOpenItems() }
      let gone = live
      self.generation += 1
      live = nil
      await gone?.stop()
      await saving { try await self.nativeSessionGone() }
      if run != .nativeSessionGone { setRun(.nativeSessionGone) }
    case .exited:
      await saving { try await self.finishOpenItems() }
      self.generation += 1
      live = nil
      await endTurn()
    }
  }

  // MARK: Helpers

  private static let idleGoalText =
    "Stopped working toward the goal: the last three turns did nothing. Send a message to resume."

  private static let goneError = ProtocolError(
    .nativeSessionGone, "The runtime no longer has this chat's session. Continuing the chat picks it up in a new one.")

  private static let goneText = "The runtime no longer has this chat's session."

  private static let continuedText = "Continued in a new session; the runtime had lost the earlier one."

  private static let movedCacheText = "A new session picks it up, without the earlier prompt cache."

  private static let closedError = ProtocolError(.failed, "This session's runtime was stopped. Try again.")

  private static let switchedError = ProtocolError(.failed, "The chat switched to another harness meanwhile. Choose again.")

  /// The runtime while it opens: what it resumes, and the open itself.
  private struct Opening {
    package let number: Int
    package let handle: String?
    package let task: Task<any RuntimeSession, any Error>
  }

  /// The live native session, opening or resuming it when needed. When the
  /// runtime has lost it, the chat says so; a fresh one is started under a
  /// chat that has had a turn only once the person continues it
  /// (`continueSession`).
  ///
  /// Only `runtime.open` runs outside the lane, in an opening shared by
  /// everyone who needs the runtime while it opens, so it opens once. Its
  /// result is taken in under the lane (`settle`), and the runtime's events
  /// are handled only from then on, so nothing is saved or announced
  /// between a subscriber's snapshot and its events.
  /// With `lettingGo` the caller lets go of the lane while it waits, which
  /// can be seconds, so the chat can be opened meanwhile; the caller then
  /// decides again what it decided before. Without it the lane stays held,
  /// for a caller in the middle of something that must follow the open.
  private func openLive(lettingGo: Bool = false, changing: SessionChoices = SessionChoices()) async throws -> any RuntimeSession {
    let kind = runtime.kind
    while true {
      if !changing.isEmpty, runtime.kind != kind { throw Self.switchedError }
      if let live { return live }
      let joined = self.opening != nil
      let opening = try await currentOpening(changing: changing)
      let result: Result<any RuntimeSession, any Error>
      if lettingGo {
        leave()
        result = await opening.task.result
        await enter()
      } else {
        result = await opening.task.result
      }
      do {
        if let opened = try await settle(opening, result) { return opened }
      } catch let error as ProtocolError where joined && !changing.isEmpty && error.code == .failed {
        // The opening already in flight may have failed on the very
        // choice this caller is replacing. Open with its change below.
        continue
      }
      // Another caller back first took a failed open and said why; this one
      // opens it again, as a caller after a failed open always has.
    }
  }

  /// A choice the runtime no longer offers can fall back. A failed change
  /// to one it still offers must not silently run and save another choice.
  private static func restore(_ runtime: any Runtime, _ start: RuntimeStart) async throws -> any RuntimeSession {
    let opened = try await runtime.open(start)
    if let reason = refusal(start.choices, await opened.configuration, onlyOffered: true) {
      if start.nativeHandle == nil { await runtime.discard(opened) } else { await opened.stop() }
      throw RuntimeError.failed(reason)
    }
    return opened
  }

  /// The opening under way, or a new one. Under the lane, so two never start
  /// together. Its task touches nothing of the host.
  private func currentOpening(changing: SessionChoices) async throws -> Opening {
    if let opening { return opening }
    guard !closed else { throw Self.closedError }
    guard let session = try await library.session(sessionID) else { throw ProtocolError(.notFound, "No session \(sessionID).") }
    // What was saved, also for a runtime that opens before anyone subscribes
    // (after a create, for a schedule or another agent).
    saved = SessionChoices(model: session.model, thinking: session.thinking, permission: session.permission, speed: session.speed)
    let native = try await library.nativeSession(for: sessionID)
    // A continued chat has no handle until its new native session opens.
    let handle = native.flatMap { $0.handle.isEmpty ? nil : $0.handle }
    let updating = handle != nil && handle == retiredHandle
    let newToChat = native?.fresh == true
    lastSequence = try await library.items(sessionID: sessionID, beforeSequence: .max, limit: 1).last?.sequence ?? 0
    // A refused choice stays saved until a replacement takes. Check the
    // replacement itself on resume, along with the other saved choices.
    let choices = saved.merging(changing)
    var start = RuntimeStart(sessionID: sessionID, directory: try await workingDirectory(session), nativeHandle: handle,
                             choices: choices, tools: await tools?(), sessionTools: sessionTools)
    configurations.prepare(&start, for: runtime.kind)
    let runtime = runtime, library = library, sessionID = sessionID
    openings += 1
    let opening = Opening(number: openings, handle: handle, task: Task {
      do {
        let opened = try await native == nil ? runtime.open(start) : Self.restore(runtime, start)
        if updating {
          let actual = await opened.configuration
          let accepted = SessionChoices(model: actual.model, thinking: actual.thinking, permission: actual.permission, speed: actual.speed)
          guard opened.nativeHandle == handle, choices.removing(accepted).isEmpty else {
            await opened.stop()
            throw RuntimeError.failed("The updated runtime could not restore the native session and its saved choices.")
          }
        }
        return opened
      } catch RuntimeError.nativeSessionGone {
        if updating { throw RuntimeError.nativeSessionGone }
        // Nothing was ever said in this chat, or the native session has
        // taken no part in it yet (as a continued chat's before its first
        // turn), so a new one, given the conversation so far, loses nothing.
        if !newToChat, try await library.hasItems(sessionID) { throw RuntimeError.nativeSessionGone }
        var fresh = start
        fresh.nativeHandle = nil
        return try await Self.restore(runtime, fresh)
      }
    })
    self.opening = opening
    // Views that know no options yet hear that they are coming (`shown`).
    if configurations.configuration(runtime.kind) == nil { broadcast(.configuration(shown)) }
    return opening
  }

  /// Takes in what an opening opened, under the lane. The first caller back
  /// takes it: it becomes the live session, or its failure is said as it
  /// always was. A caller back later finds it taken: it gets the live
  /// session, or nil to open again after a failure. After a stop or
  /// deletion (`abandonOpening`) it is refused.
  private func settle(_ opening: Opening, _ result: Result<any RuntimeSession, any Error>) async throws
    -> (any RuntimeSession)? {
    guard self.opening?.number == opening.number else {
      if let live { return live }
      if closed { throw Self.closedError }
      if run == .nativeSessionGone { throw Self.goneError }
      return nil
    }
    self.opening = nil
    let opened: any RuntimeSession
    switch result {
    case .success(let session):
      opened = session
    case .failure(let error):
      broadcast(.configuration(shown))
      if let error = error as? RuntimeError, case .nativeSessionGone = error {
        try await nativeSessionGone()
        throw Self.goneError
      }
      let action = opening.handle == nil ? "start" : "resume this session"
      throw ProtocolError(.failed, "\(runtime.kind.rawValue) could not \(action): \(error)")
    }
    // A session deleted while its runtime opened is not written to; the
    // deletion ends this host once it reaches it.
    do {
      guard try await library.session(sessionID) != nil else { throw ProtocolError(.notFound, "No session \(sessionID).") }
      if opening.handle != opened.nativeHandle {
        try await library.setNativeSession(sessionID, runtime: runtime.kind, handle: opened.nativeHandle)
      }
    } catch {
      await opened.stop()
      broadcast(.configuration(shown))
      throw error
    }
    await takeLive(opened)
    return opened
  }

  /// An opened native session becomes the live one, whose events are
  /// handled from now on.
  private func takeLive(_ opened: any RuntimeSession) async {
    generation += 1
    let current = generation
    live = opened
    retiredHandle = nil
    // It started with the saved choices, pending ones included. Whatever it
    // did not take is what is saved and shown now.
    pending = SessionChoices()
    adopt(await opened.configuration)
    await saveChoices()
    // Where nothing says yet what the runtime was last used with, this does.
    // Its first opening only: a later one may run what another agent chose.
    if seedsLastUsed {
      seedsLastUsed = false
      configurations.seed(runtime.kind, RuntimeChoices(model: saved.model, thinking: saved.thinking, permission: saved.permission))
    }
    broadcast(.configuration(shown))
    Task { [weak self] in
      for await event in opened.events { await self?.handle(event, generation: current) }
    }
  }

  /// A stop or deletion that comes while the runtime opens waits for it,
  /// then stops it, so no runtime process outlives its host and nothing is
  /// written for it; whoever else waits for that opening is refused. The
  /// lane stays held meanwhile, as it was while an open held it.
  private func abandonOpening() async {
    guard let opening else { return }
    self.opening = nil
    if case .success(let opened) = await opening.task.result { await opened.stop() }
    broadcast(.configuration(shown))
  }

  package func checkUpdate(_ kind: RuntimeKind) async {
    await enter()
    defer { leave() }
    if runtime.kind == kind { await retireIfIdle() }
  }

  /// Under the session lane. Defer to the next interaction if the process
  /// still owns work, including work that continues beyond a turn boundary.
  private func retireIfIdle() async {
    guard run == .idle, !closed, !moving, pendingMove == nil, prompts.isEmpty,
          inProgress.isEmpty, pending.isEmpty, changesInFlight == 0, let process = live as? any UpdatableSession,
          process.outdated, let agents = try? await library.subagents(of: sessionID),
          !agents.contains(where: { $0.working || $0.waitingOnSubagents }),
          await process.idleForUpdate() else { return }
    retiredHandle = process.nativeHandle
    await shutDown()
  }

  private func shutDown() async {
    guard let live else { return }
    generation += 1
    self.live = nil
    await live.stop()
  }

  /// Output with no turn running is a turn the runtime started by itself.
  /// It runs like any other: it shows as running, Stop interrupts it, its
  /// items are saved as they finish, and it ends with `turnFinished`.
  /// Its native session is given nothing, and stays as far behind the chat
  /// as it was.
  private func runtimeStarted() async {
    runtimeTurn = true
    goalTurn = false
    turnActed = false
    stopAsked = false
    turnRan = stamp()
    try? await library.setTurnRunning(sessionID, true)
    setRun(.running)
  }

  /// Whatever ends a turn ends its run state, marker and prompts, even when
  /// a write failed. Its caller saves what the turn left open first, and
  /// says whether it ended neither failed nor stopped (`taken`).
  private func endTurn(taken: Bool = false) async {
    clearPrompts()
    if run == .running { await leaveRun(to: .idle, taken: taken) }
    // It stays pending until the move holds the lane, so a message or Stop meanwhile still keeps it here.
    if let move = pendingMove, run == .idle, !moving {
      moving = true
      Task { await self.runMove(move) }
    }
  }

  /// The one way out of a running turn. When it ended is saved before views
  /// hear it ended, so a view that watched it and one that opens the chat
  /// later time it the same, with "stopped" when Stop was asked while it
  /// ran, and the harness and model it ran with; the running flag clears in
  /// the same write. A turn that ends with nothing said, failed or stopped,
  /// leaves its message, and what it was handing its native session, to the
  /// next turn; one that ends otherwise (`taken`) took them.
  private func leaveRun(to state: RunState, taken: Bool = false) async {
    // A lost native session drops a move waiting for the turn to end.
    if state != .idle { pendingMove = nil }
    if run == .running {
      turnEnded()
      let ran = turnRan, levels = untaken && taken
      turnRan = nil
      untaken = false
      do {
        try await finish(.notice(Notice(kind: .turnEnded, text: stopAsked ? "stopped" : movesOn ? "moved" : "", ran: ran)),
                         id: UUID().uuidString.lowercased(), endingTurn: true, taken: levels)
      } catch {
        try? await library.setTurnRunning(sessionID, false)
      }
      setRun(state)
    } else if run != state {
      setRun(state)
    }
  }

  /// A running turn ended, however: a harness with its own history is told
  /// to have its usage read soon (`UsageScanner`).
  private func turnEnded() {
    if runtime.kind.usageFromHistory { historyTurns?.tell() }
  }

  /// Tells every open view the session's goal now.
  package func goalChanged(_ goal: String?) {
    guard goal != configuration.goal else { return }
    configuration.goal = goal
    broadcast(.configuration(shown))
  }

  private func adopt(_ configuration: SessionConfiguration) {
    var configuration = configuration
    configuration.goal = self.configuration.goal
    // A pending choice the runtime has now taken is no longer pending.
    pending = pending.removing(SessionChoices(model: configuration.model, thinking: configuration.thinking,
                                              permission: configuration.permission, speed: configuration.speed))
    guard configuration != self.configuration else { return }
    self.configuration = configuration
    configurations.observe(runtime.kind, configuration)
    broadcast(.configuration(shown))
  }

  /// Saves the choices shown, pending ones included, so a restart keeps them.
  /// A thinking level belongs to its model: another model with none shown
  /// keeps none, and so does a running model with none selected. A speed
  /// belongs to the chat: one the running model does not list now (its
  /// account's catalog not read yet, or a model without it) stays saved,
  /// and is given again as the runtime next opens.
  private func saveChoices() async {
    let shown = shown
    let otherModel = shown.model != nil && shown.model != saved.model
    let noneSelected = live != nil && shown.model != nil && shown.thinking == nil
    let clearing = otherModel || noneSelected
    let unlisted = live != nil && saved.speed.map { speed in !configuration.speeds.contains { $0.id == speed } } == true
    let speed = pending.speed ?? (unlisted ? saved.speed : shown.speed ?? saved.speed)
    saved = SessionChoices(model: shown.model ?? saved.model, thinking: shown.thinking ?? (clearing ? nil : saved.thinking),
                           permission: shown.permission ?? saved.permission, speed: speed)
    try? await library.setSessionChoices(sessionID, model: shown.model, thinking: shown.thinking, permission: shown.permission,
                                         speed: speed, clearingThinking: clearing)
  }

  /// The person's choices took: those, as saved now, are what the runtime
  /// was last used with, for every machine's next new session. Only those:
  /// another session or a channel may have made the others. A thinking level
  /// belongs to its model, so the two are recorded together.
  /// A model chosen alone keeps the level last used with that same model;
  /// with another, none was chosen.
  /// `shown`: what the change replied with, which they saw.
  /// A choice the runtime did not take, as OpenCode may leave a level
  /// without a word, is not theirs, nor is the model it would go with.
  package func chosenByPerson(_ choices: SessionChoices, as shown: SessionConfiguration) async {
    let now = SessionChoices(model: shown.model ?? saved.model, thinking: shown.thinking, permission: shown.permission ?? saved.permission)
    var choices = choices
    // A speed is the chat's own: a new chat starts at the standard one.
    choices.speed = nil
    if let model = choices.model, model != now.model { choices.model = nil }
    if let thinking = choices.thinking, thinking != now.thinking { choices.thinking = nil }
    if let permission = choices.permission, permission != now.permission { choices.permission = nil }
    guard !choices.isEmpty else { return }
    await configurations.record(runtime.kind) { [choices] last in
      var next = last
      if choices.thinking != nil {
        next.model = now.model
        next.thinking = now.thinking
      } else if choices.model != nil {
        if now.model != last.model { next.thinking = nil }
        next.model = now.model
      }
      if choices.permission != nil { next.permission = now.permission }
      return next
    }
  }

  private func nativeSessionGone() async throws {
    clearPrompts()
    try await library.markNativeSessionGone(sessionID)
    await leaveRun(to: .nativeSessionGone)
    try await finish(.notice(Notice(kind: .nativeSessionGone, text: Self.goneText)), id: UUID().uuidString.lowercased())
  }

  /// Runs a write. When it fails the items in progress are dropped (the
  /// runtime's native log still has them) and the process is stopped, so the
  /// session is never left stuck.
  private func saving(_ body: () async throws -> Void) async {
    do {
      try await body()
    } catch {
      dropOpenItems()
      await shutDown()
      await endTurn()
    }
  }

  /// Adds streamed output to a tool call in progress and passes it on.
  /// Past the limit only its start and latest end are kept, and nothing more
  /// is passed on until the call finishes.
  private func appendOutput(_ delta: String, to id: String) {
    let keep = ToolOutput.limit / 2
    if var kept = overflow[id] {
      let tail = (kept.tail + delta).unicodeScalars
      if tail.count > keep { kept.omitted += tail.count - keep }
      kept.tail = String(tail.suffix(keep))
      overflow[id] = kept
      return
    }
    guard let index = inProgress.firstIndex(where: { $0.id == id }), case .toolCall(var call) = inProgress[index].content else { return }
    let output = (call.output ?? "") + delta
    let scalars = output.unicodeScalars
    if output.utf8.count > ToolOutput.limit, scalars.count > ToolOutput.limit {
      overflow[id] = (String(scalars.prefix(keep)), String(scalars.suffix(keep)), scalars.count - 2 * keep)
      return
    }
    call.output = output
    inProgress[index].content = .toolCall(call)
    broadcast(.toolOutput(itemID: id, delta: delta))
  }

  /// A tool call's latest state with the output streamed so far, unless the
  /// call brings output of its own.
  /// A call in progress as a runtime's update leaves it: it keeps where it
  /// started, and a thought keeps the last title that says something, so a
  /// later update titled only "Thinking" does not take it back, for every
  /// view and in the saved item.
  package static func updated(_ call: ToolCall, from previous: ToolCall) -> ToolCall {
    var call = call
    call.start = previous.start
    func says(_ title: String?) -> Bool {
      guard let title = title?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty else { return false }
      return !["thinking", "thought", "reasoning"].contains(title.lowercased())
    }
    if call.kind == .thinking, previous.kind == .thinking, !says(call.title), says(previous.title) {
      call.title = previous.title
    }
    return call
  }

  private func withOutput(_ call: ToolCall, of id: String) -> ToolCall {
    var call = call
    if call.output?.isEmpty ?? true {
      if let kept = overflow[id] {
        call.output = ToolOutput.joined(head: kept.head, tail: kept.tail, omitted: kept.omitted)
      } else if let item = inProgress.first(where: { $0.id == id }), case .toolCall(let previous) = item.content,
                previous.output?.isEmpty == false {
        call.output = previous.output
      }
    } else {
      overflow[id] = nil
    }
    return call
  }

  /// Writes a finished item to the library, then announces it. A tool
  /// call's input and output are capped first.
  private func finish(_ content: ItemContent, id: String, author: ItemAuthor? = nil, endingTurn: Bool = false,
                      taken: Bool = false, beginningTurn: Library.TurnStart? = nil) async throws {
    var content = content
    if case .toolCall(let call) = content {
      content = .toolCall(ToolOutput.capped(call))
      if GitHubCommands.touchesGitHub(call) { pullRequests?.ran(sessionID) }
    }
    overflow[id] = nil
    do {
      let item = try await library.appendItem(sessionID: sessionID, id: id, content: content, author: author,
                                              endingTurn: endingTurn, taken: taken, beginningTurn: beginningTurn)
      lastSequence = item.sequence
      if case .userMessage = content, let channelID = author?.channelID {
        channelReplyConversations[channelID] = author?.channelConversation
      }
      inProgress.removeAll { $0.id == id }
      broadcast(.itemFinished(item))
    } catch {
      if inProgress.contains(where: { $0.id == id }) {
        inProgress.removeAll { $0.id == id }
        broadcast(.itemDropped(itemID: id))
      }
      throw error
    }
  }

  private func finishAssistant() async throws {
    guard let id = assistantItemID else { return }
    assistantItemID = nil
    guard let item = inProgress.first(where: { $0.id == id }) else { return }
    try await finish(item.content, id: id)
  }

  /// Ends whatever a turn left open: its text so far is its message, and a
  /// tool call without a result failed.
  private func finishOpenItems() async throws {
    try await finishAssistant()
    let open = toolItemIDs
    toolItemIDs.removeAll()
    for (_, id) in open {
      guard let item = inProgress.first(where: { $0.id == id }), case .toolCall(let open) = item.content else { continue }
      var call = open
      if let kept = overflow[id] { call.output = ToolOutput.joined(head: kept.head, tail: kept.tail, omitted: kept.omitted) }
      if call.output == nil && call.kind != .plan { call.failed = true }
      try await finish(.toolCall(call), id: id)
    }
  }

  private func dropOpenItems() {
    assistantItemID = nil
    toolItemIDs.removeAll()
    overflow.removeAll()
    for item in inProgress { broadcast(.itemDropped(itemID: item.id)) }
    inProgress.removeAll()
  }

  private func resolvePrompt(_ id: String) {
    guard prompts.contains(where: { $0.id == id }) else { return }
    prompts.removeAll { $0.id == id }
    broadcast(.answered(promptID: id))
    post()
    subagents?.promptResolved(sessionID, id)
  }

  private func clearPrompts() {
    for id in Array(secretWaiters.keys) { finishSecret(id, ["status": .string("cancelled")]) }
    secretResults.removeAll()
    for waiting in ownPrompts.values { waiting.resume(returning: .declined) }
    ownPrompts.removeAll()
    for prompt in prompts { broadcast(.answered(promptID: prompt.id)) }
    let cleared = prompts
    prompts.removeAll()
    post()
    for prompt in cleared { subagents?.promptResolved(sessionID, prompt.id) }
  }

  private func setRun(_ state: RunState) {
    run = state
    broadcast(.runState(state))
    post()
  }

  /// Tells the lists what this session is doing now, and what it waits on:
  /// an approval, which only the person gives, before a question.
  private func post() {
    board.set(SessionRunState(sessionID: sessionID, run: run, awaiting: Subagents.foremost(prompts)?.kind))
  }

  /// Hands an event to every subscriber without waiting. One that has fallen
  /// too far behind is ended with an error instead of growing without bound.
  private func broadcast(_ event: SessionEvent) {
    for (id, continuation) in subscribers {
      if case .dropped = continuation.yield(event) {
        subscribers[id] = nil
        continuation.finish(throwing: SubscriberTooSlow())
      }
    }
  }

  private func unsubscribe(_ id: UUID) {
    subscribers[id] = nil
  }

  private func enter() async {
    if !busy {
      busy = true
      return
    }
    await withCheckedContinuation { waiting.append($0) }
  }

  private func leave() {
    if waiting.isEmpty { busy = false } else { waiting.removeFirst().resume() }
  }

  /// Nothing that holds the session's lane waits for this one, so the two never wait on each other.
  private func enterSending() async {
    if !sending {
      sending = true
      return
    }
    await withCheckedContinuation { sendsWaiting.append($0) }
  }

  private func leaveSending() {
    if sendsWaiting.isEmpty { sending = false } else { sendsWaiting.removeFirst().resume() }
  }
}

/// The refusal of what only an owner can do, by a server that is not the
/// owner. For a machine it is `notOwner`, naming it, so the caller asks that
/// machine's server. A device listens on nothing, so for a device it is
/// `ownerUnreachable`: what it owns is carried on there.
package func notOwner(_ ownerID: String, _ message: String, library: Library) async -> ProtocolError {
  guard let owner = try? await library.machine(ownerID), owner.platform.isDevice else {
    return ProtocolError(.notOwner, message, machineID: ownerID)
  }
  let kind = owner.platform == .iPad ? "an iPad" : "an iPhone"
  return ProtocolError(.ownerUnreachable, "That is on \(owner.name), \(kind), which cannot be reached from here.",
                       machineID: ownerID)
}

extension Library {
  /// What a device goes by everywhere.
  package func deviceName(_ machineID: String) async -> String {
    (try? await machine(machineID))?.name ?? "another device"
  }
}

/// What each session host here tells the watcher; a host is made before it starts.
package final class PullRequestHook: Sendable {
  private let action = Mutex<(@Sendable (String) async -> Void)?>(nil)

  package func set(_ value: @escaping @Sendable (_ sessionID: String) async -> Void) { action.withLock { $0 = value } }

  /// The session's agent pushed, or ran `gh pr` or `gh run`.
  func ran(_ sessionID: String) {
    guard let action = action.withLock({ $0 }) else { return }
    Task { await action(sessionID) }
  }
}
