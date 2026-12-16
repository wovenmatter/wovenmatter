import Foundation
import WovenProtocol

/// Each session or channel has its own disposable browser. The registry lives on
/// the caller's server. Tab identifiers never become ordinary CEF tabs.
actor BackgroundBrowsers {
  private enum Owner: Hashable {
    case session(String), channel(String)
    var channel: String? { if case .channel(let id) = self { id } else { nil } }
  }
  nonisolated let machineID: String
  private let store: BrowserStore
  private var workers: [Owner: BrowserWorker] = [:]
  private var maintenance: Task<Void, Never>?
  private var stopped = false

  init(store: BrowserStore) {
    self.store = store
    machineID = store.machineID
  }

  func permits(_ caller: ToolCaller) async -> Bool {
    guard !stopped, caller.machineID == machineID, caller.sessionID != nil || caller.channelID != nil else { return false }
    return (try? await store.allowed(channel: caller.channelID)) == true
  }

  func run(_ caller: ToolCaller, input: JSONValue) async throws -> ToolResult {
    guard await permits(caller), !stopped else {
      throw ToolFailure("Allow background browsing for this machine and caller in Settings → Browser.")
    }
    let owner: Owner
    if let channel = caller.channelID { owner = .channel(channel) }
    else if let session = caller.sessionID { owner = .session(session) }
    else { throw ToolFailure("A background browser needs a session or channel.") }
    if workers[owner] == nil {
      if input["action"]?.string == "tabs" { return .text("[]") }
      guard input["action"]?.string == "open" else { throw ToolFailure("The background tab is gone. Open a new one.") }
      guard workers.count < 6 else { throw ToolFailure("Close an idle background browser first.") }
      let worker = try BrowserWorker(store: store, channel: owner.channel)
      workers[owner] = worker
      startMaintenance()
    }
    guard let worker = workers[owner] else { throw ToolFailure("Browser closed.") }
    return try await worker.agent(input)
  }

  func view(_ command: LiveBrowserCommand, from machine: String) async throws -> LiveBrowserReply {
    guard !stopped, try await store.allowed() else { throw ProtocolError(.refused, "Background browsing is off.") }
    let viewer = machine + ":" + command.viewer.uuidString
    var tabs: [LiveBrowserTab] = []
    for (owner, worker) in workers {
      if command.action != .list, let id = command.tab, !id.hasPrefix(worker.prefix) { continue }
      guard try await store.allowed(channel: owner.channel) else { continue }
      if command.action != .list {
        guard let tab = command.tab, tab.hasPrefix(worker.prefix) else { break }
        return try await worker.view(command, viewer: viewer)
      }
      if let list = try? await worker.view(command, viewer: viewer).tabs { tabs += list }
    }
    guard command.action == .list else { throw ProtocolError(.notFound, "That live tab closed.") }
    var reply = LiveBrowserReply()
    reply.tabs = tabs.sorted { $0.id < $1.id }
    return reply
  }

  private func startMaintenance() {
    guard maintenance == nil else { return }
    maintenance = Task { [weak self] in
      while !Task.isCancelled {
        do { try await Task.sleep(for: .seconds(3)) } catch { return }
        await self?.maintain()
      }
    }
  }

  private func maintain() async {
    await withTaskGroup(of: Void.self) { group in
      for (owner, worker) in workers {
        group.addTask { [weak self] in
          if await !worker.tick() { await self?.remove(owner, worker) }
        }
      }
    }
    if workers.isEmpty { maintenance?.cancel(); maintenance = nil }
  }

  private func remove(_ owner: Owner, _ worker: BrowserWorker) async {
    if workers[owner] === worker { workers.removeValue(forKey: owner) }
    await worker.stop()
  }

  func stop() async {
    stopped = true
    maintenance?.cancel()
    let live = workers.values
    workers.removeAll()
    for worker in live { await worker.stop() }
  }
}

private actor BrowserWorker {
  private struct Message: Encodable {
    var id = UUID()
    let kind: String
    var input: JSONValue?
    var command: LiveBrowserCommand?
    var viewer: String?
    var setting: [BrowserCookie]?
    var removing: [BrowserCookie.Key]?
  }
  private struct Answer: Decodable {
    let id: UUID
    var error: String?
    var view: LiveBrowserReply?
    var cookies: [BrowserCookie]?
    var rejected: [BrowserCookie.Key]?
    var result: ToolResult?
  }
  nonisolated let prefix = "live-" + UUID().uuidString.lowercased() + "-"
  private let process: ChildProcess
  private let channel: String?
  private let store: BrowserStore
  private var waiting: [UUID: CheckedContinuation<Answer, any Error>] = [:]
  private var reader: Task<Void, Never>?
  private var stopped = false
  private var prepared = false
  private var busy = false
  private var syncing = false
  private var shared: Bool?
  private var agreed: [BrowserCookie.Key: BrowserCookie] = [:]
  private var last = Set<BrowserCookie.Key>()
  private var used = ContinuousClock.now

  init(store: BrowserStore, channel: String?) throws {
    self.channel = channel
    self.store = store
    guard let node = Resources.node else { throw ToolFailure("Bundled Node is unavailable.") }
    let root = Resources.defaultAgent
    process = try ChildProcess(executable: node, arguments: [root.appendingPathComponent("src/background-browser.mjs").path,
                                prefix], directory: root.path, environment: [:])
  }

  private func request(_ packet: Message, timeout: Duration = .seconds(25)) async throws -> Answer {
    guard !stopped, process.isRunning, waiting.count < 24 else { throw ToolFailure("Background browser unavailable or busy.") }
    if reader == nil {
      reader = Task { [weak self, process] in
        for await line in process.lines {
          guard let answer = try? Wire.decoder.decode(Answer.self, from: Data(line.utf8)) else { break }
          await self?.receive(answer)
        }
        await self?.stop()
      }
    }
    let data = try Wire.encoder.encode(packet)
    let timer = Task {
      do { try await Task.sleep(for: timeout) } catch { return }
      waiting.removeValue(forKey: packet.id)?.resume(throwing: ToolFailure("Browser request timed out."))
    }
    defer { timer.cancel() }
    return try await withCheckedThrowingContinuation { continuation in
      waiting[packet.id] = continuation
      process.send(String(decoding: data, as: UTF8.self))
    }
  }

  private func receive(_ answer: Answer) {
    guard let continuation = waiting.removeValue(forKey: answer.id) else { return }
    if let error = answer.error { continuation.resume(throwing: ToolFailure(error)) }
    else { continuation.resume(returning: answer) }
  }

  func stop() async {
    guard !stopped else { return }
    stopped = true
    reader?.cancel()
    for waiter in waiting.values { waiter.resume(throwing: ToolFailure("Background browser stopped.")) }
    waiting.removeAll()
    await process.stop()
  }

  func agent(_ input: JSONValue) async throws -> ToolResult {
    guard !busy, !stopped else { throw ToolFailure("Background browser busy. Try again.") }
    busy = true
    defer { busy = false }
    used = .now
    if !prepared {
      do {
        // Check grants again before handing the new process any cookies.
        _ = try await request(Message(kind: "read"))
        let enabled = await store.enabled()
        shared = enabled
        guard try await store.allowed(channel: channel) else { throw ToolFailure("Access revoked.") }
        if enabled {
          let held = try await store.cookies()
          let applied = try await request(Message(kind: "apply", setting: held))
          agreed = Dictionary(uniqueKeysWithValues: held.map { ($0.key, $0) })
          last = Set(agreed.keys).subtracting(applied.rejected ?? [])
        }
        prepared = true
      } catch { await stop(); throw error }
    }
    guard await authorized() else { await stop(); throw ToolFailure("Background access changed.") }
    guard let result = try await request(Message(kind: "agent", input: input)).result else {
      throw ToolFailure("Missing browser result.")
    }
    if shared == true { try await synchronize() }
    return result
  }

  func view(_ command: LiveBrowserCommand, viewer: String) async throws -> LiveBrowserReply {
    guard prepared, await authorized() else { throw ProtocolError(.refused, "Browser unavailable.") }
    if command.action != .list { used = .now }
    guard let reply = try await request(Message(kind: "view", command: command, viewer: viewer)).view else {
      throw ProtocolError(.failed, "Missing browser frame.")
    }
    return reply
  }

  private func authorized() async -> Bool {
    guard !stopped, (try? await store.allowed(channel: channel)) == true else { return false }
    let enabled = await store.enabled()
    return shared == nil || shared == enabled
  }

  func tick() async -> Bool {
    guard await authorized(), process.isRunning, used.duration(to: .now) < .seconds(1800) else { return false }
    if prepared && !busy && !syncing {
      do {
        if shared == true { try await synchronize() }
        let count = try await request(Message(kind: "status")).view?.tabs?.count
        if count == 0 && !busy { return false }
      } catch {
        // A stalled cookie read need not take a live page down with it.
        guard await authorized(), process.isRunning else { return false }
        return (try? await request(Message(kind: "status"), timeout: .seconds(5))) != nil
      }
    }
    return true
  }

  private func synchronize() async throws {
    guard !syncing else { return }
    syncing = true
    defer { syncing = false }
    guard let read = try await request(Message(kind: "read")).cookies, await authorized() else {
      throw ToolFailure("Browser access changed.")
    }
    let delta = BrowserSignIns.changes(in: read, last: last, agreed: &agreed, now: Date().timeIntervalSince1970)
    let saved = try await delta.changes.isEmpty ? store.cookies() : store.save(delta.changes)
    let held = Dictionary(uniqueKeysWithValues: saved.map { ($0.key, $0) })
    let edits = BrowserSignIns.updates(previous: agreed, held: held, submitted: Set(delta.changes.map(\.key)), observed: read)
    let setting = delta.lost ? Array(held.values) : edits.setting
    var rejected = [BrowserCookie.Key]()
    if !setting.isEmpty || !edits.removing.isEmpty {
      rejected = try await request(Message(kind: "apply", setting: setting, removing: edits.removing)).rejected ?? []
    }
    last = delta.keys.union(setting.map(\.key)).subtracting(edits.removing).subtracting(rejected)
    agreed = held
  }
}
