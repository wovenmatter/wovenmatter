import Foundation
import Synchronization
import WovenLibrary
import WovenProtocol
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
#if canImport(Security)
import Security
#endif

/// Where this machine keeps what never leaves it: its private key and its
/// own settings and markers. Never the library.
public protocol SecretStore: Sendable {
  func read(_ name: String) throws -> Data?
  /// Writes a secret, or removes it when `data` is nil.
  func write(_ name: String, _ data: Data?) throws
}

/// The secret that holds the key the window shows for the browser's sign-ins.
public let browserWindowSecret = "browser-window"

/// The Keychain on a Mac and a private file on Linux. On a Mac,
/// `WOVEN_SECRET_STORE=file` uses the private file instead.
public func standardSecretStore(dataFolder: URL, machineID: String) -> any SecretStore {
    #if canImport(Security)
    if ProcessInfo.processInfo.environment["WOVEN_SECRET_STORE"] != "file" {
      return KeychainSecretStore(account: machineID)
    }
    #endif
  return FileSecretStore(file: dataFolder.appendingPathComponent("secrets.json"))
}

/// Secrets in one JSON file that only this user can read.
public final class FileSecretStore: SecretStore {
  private let file: URL
  private let lock = Mutex(())

  public init(file: URL) {
    self.file = file
  }

  public func read(_ name: String) throws -> Data? {
    try lock.withLock { _ in try load()[name].flatMap { Data(base64Encoded: $0) } }
  }

  public func write(_ name: String, _ data: Data?) throws {
    try lock.withLock { _ in
      var all = try load()
      all[name] = data?.base64EncodedString()
      try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
      let partial = file.appendingPathExtension("partial")
      FileManager.default.createFile(atPath: partial.path, contents: nil, attributes: [.posixPermissions: 0o600])
      try JSONEncoder().encode(all).write(to: partial)
      // rename(2) replaces the old file in one step, on every platform.
      guard rename(partial.path, file.path) == 0 else { throw RuntimeError.failed("Could not save \(file.path).") }
    }
  }

  private func load() throws -> [String: String] {
    guard let data = try? Data(contentsOf: file) else { return [:] }
    return try JSONDecoder().decode([String: String].self, from: data)
  }
}

#if canImport(Security)
/// Secrets as generic passwords in the login Keychain, kept on this Mac
/// only. `account` separates one data folder's machine from another's.
public struct KeychainSecretStore: SecretStore {
  private let service = "Woven Matter"
  private let account: String

  public init(account: String) {
    self.account = account
    // Nobody may be at this Mac. A read that would need a Keychain prompt
    // fails with its reason instead of waiting on one. Process-wide.
    SecKeychainSetUserInteractionAllowed(false)
  }

  private func query(_ name: String) -> [String: Any] {
    [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
     kSecAttrAccount as String: account + "/" + name, kSecUseDataProtectionKeychain as String: false]
  }

  public func read(_ name: String) throws -> Data? {
    var query = query(name)
    query[kSecReturnData as String] = true
    query[kSecMatchLimit as String] = kSecMatchLimitOne
    var result: AnyObject?
    let status = SecItemCopyMatching(query as CFDictionary, &result)
    if status == errSecItemNotFound { return nil }
    guard status == errSecSuccess else { throw RuntimeError.failed("The Keychain refused to read \(name) (\(status)).") }
    return result as? Data
  }

  public func write(_ name: String, _ data: Data?) throws {
    let query = query(name)
    guard let data else {
      let status = SecItemDelete(query as CFDictionary)
      guard status == errSecSuccess || status == errSecItemNotFound else {
        throw RuntimeError.failed("The Keychain refused to remove \(name) (\(status)).")
      }
      return
    }
    // Keep the old item intact if writing the new value fails.
    let update = SecItemUpdate(query as CFDictionary, [kSecValueData: data] as CFDictionary)
    if update == errSecSuccess { return }
    guard update == errSecItemNotFound else { throw RuntimeError.failed("The Keychain refused to save \(name) (\(update)).") }
    var item = query
    item[kSecValueData as String] = data
    item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
    let status = SecItemAdd(item as CFDictionary, nil)
    guard status == errSecSuccess else { throw RuntimeError.failed("The Keychain refused to save \(name) (\(status)).") }
  }
}
#endif

/// Signals that something kept in `Secrets` changed, to each listener: one
/// signal waits for a listener that is busy, however many changes came meanwhile.
final class SecretChanges: Sendable {
  private let listeners = Mutex<[UUID: AsyncStream<Void>.Continuation]>([:])

  func stream() -> AsyncStream<Void> {
    let (stream, continuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
    let id = UUID()
    listeners.withLock { $0[id] = continuation }
    continuation.onTermination = { [weak self] _ in _ = self?.listeners.withLock { $0.removeValue(forKey: id) } }
    return stream
  }

  func send() {
    for continuation in listeners.withLock({ Array($0.values) }) { continuation.yield() }
  }
}

/// This machine's keys and secrets: its private key, the synced API keys it
/// can open, and the subscriptions its harnesses are signed in to.
actor Secrets {
  private let library: Library
  private let store: any SecretStore
  private let sharedServers: SharedModelServers
  private var sharingServers: Task<Void, Never>?
  private let privateKey: Curve25519.KeyAgreement.PrivateKey
  /// The ChatGPT and Grok subscriptions: the Codex and Grok Build sign-ins on this machine.
  nonisolated let harness: HarnessCredentials
  /// Signals each change to this machine's local model servers, for the channels runtime.
  nonisolated let localModelServersChanged = SecretChanges()

  private init(library: Library, store: any SecretStore, privateKey: Curve25519.KeyAgreement.PrivateKey,
               sharedServers: SharedModelServers, harness: HarnessCredentials) {
    self.library = library
    self.store = store
    self.sharedServers = sharedServers
    self.privateKey = privateKey
    self.harness = harness
  }

  /// Sign-ins Pi Durable once kept itself. Its ChatGPT and Grok sign-ins are now
  /// Codex's and Grok Build's own, so these are removed when the server starts.
  static let formerSignIns = ["sign-in/openai-codex", "sign-in/xai"]

  /// Loads this machine's private key, making one the first time, and
  /// publishes its public key in the machine's row. `harness` reads the
  /// harnesses' sign-ins; by default none is read.
  static func open(library: Library, store: any SecretStore, harness: HarnessCredentials = .nothing()) async throws -> Secrets {
    let key: Curve25519.KeyAgreement.PrivateKey
    if let raw = try store.read("machine-key") {
      key = try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: raw)
    } else {
      key = Curve25519.KeyAgreement.PrivateKey()
      try store.write("machine-key", key.rawRepresentation)
    }
    for name in formerSignIns where (try? store.read(name)) ?? nil != nil {
      try? store.write(name, nil)
    }
    let shared = try await SharedModelServers.open(library: library, privateKey: key)
    let secrets = Secrets(library: library, store: store, privateKey: key, sharedServers: shared, harness: harness)
    shared.watch { [changes = secrets.localModelServersChanged] in changes.send() }
    return secrets
  }

  /// The key this Mac's own window shows to get the browser's sign-ins,
  /// made the first time. It stays in this Mac's secret store: the Keychain,
  /// which gives it only to this same signed program.
  func browserWindowKey() throws -> Data {
    if let key = try store.read(browserWindowSecret) { return key }
    let key = SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }
    try store.write(browserWindowSecret, key)
    return key
  }

  // MARK: Synced secrets (sealed per machine)

  /// The GitHub SSH key's secret name. It syncs like an API key but is not one.
  static let gitHubKey = "github-ssh-key"
  static let gitHubToken = "github-token"
  private static let gitHubSecrets: Set<String> = [gitHubKey, gitHubToken]

  /// Sets an API key for every machine that has a public key, or removes it everywhere.
  func setAPIKey(_ provider: String, _ key: String?) async throws {
    guard !Self.gitHubSecrets.contains(provider), !provider.hasPrefix(GatewayStore.secretPrefix) else {
      throw RuntimeError.failed("\(provider) is not an API key.")
    }
    try await setSecret(provider, key.map { Data($0.utf8) })
  }

  /// Seals a secret for every machine that has a public key, or unsets it everywhere.
  func setSecret(_ name: String, _ value: Data?) async throws {
    for (machineID, publicKey) in try await publicKeys() {
      let id = "\(name):\(machineID)"
      if let value {
        let sealed = try Sealing.seal(value, name: name, for: publicKey)
        try await library.put("sealed_secrets", id: id, ["name": .text(name), "machine_id": .text(machineID), "sealed": .blob(sealed)])
      } else if try await library.row("sealed_secrets", id: id) != nil {
        try await library.delete("sealed_secrets", id: id)
      }
    }
  }

  /// This machine's copy of a secret, opened, or nil when it has none.
  func secret(_ name: String) async throws -> Data? {
    guard let row = try await library.row("sealed_secrets", id: "\(name):\(library.machineID)"), !row.deleted,
          case .blob(let sealed)? = row.values["sealed"] else { return nil }
    return try Sealing.open(sealed, name: name, with: privateKey)
  }

  /// The API keys sealed for this machine, opened, by provider; not the
  /// GitHub credentials or the MCP gateway's values and sign-ins.
  func apiKeys() async throws -> [String: String] {
    try await openedSecrets().filter { !Self.gitHubSecrets.contains($0.key) && !$0.key.hasPrefix(GatewayStore.secretPrefix) }
      .mapValues { String(decoding: $0, as: UTF8.self) }
  }

  /// Every secret sealed for this machine, opened, by name.
  private func openedSecrets() async throws -> [String: Data] {
    var secrets: [String: Data] = [:]
    for row in try await library.rows("sealed_secrets", where: "machine_id", is: .text(library.machineID)) {
      guard case .blob(let sealed)? = row.values["sealed"], case .text(let name)? = row.values["name"],
            let opened = try? Sealing.open(sealed, name: name, with: privateKey) else { continue }
      secrets[name] = opened
    }
    return secrets
  }

  /// Seals each secret this machine holds for every machine that has never
  /// had a copy, such as one that joined since the secret was set.
  func sealForEveryMachine() async {
    guard let secrets = try? await openedSecrets(), !secrets.isEmpty, let machines = try? await publicKeys() else { return }
    for (name, value) in secrets {
      for (machineID, publicKey) in machines {
        let id = "\(name):\(machineID)"
        // A row emptied by a removal stays empty; only a machine with no row at all gets a copy.
        if (try? await library.row("sealed_secrets", id: id)) ?? nil != nil { continue }
        guard let sealed = try? Sealing.seal(value, name: name, for: publicKey) else { continue }
        _ = try? await library.put("sealed_secrets", id: id,
                                   ["name": .text(name), "machine_id": .text(machineID), "sealed": .blob(sealed)])
      }
    }
  }

  // MARK: Browser cookies (sealed per machine, in their own table)

  /// `value` sealed under `name` for each machine with a public key, or
  /// only for `machines` when given, by machine.
  func seal(_ value: Data, name: String, for machines: Set<String>? = nil) async throws -> [String: Data] {
    var sealed: [String: Data] = [:]
    for (machineID, publicKey) in try await publicKeys() where machines?.contains(machineID) ?? true {
      sealed[machineID] = try Sealing.seal(value, name: name, for: publicKey)
    }
    return sealed
  }

  /// This machine's copy of a value sealed under `name`, opened.
  func open(_ sealed: Data, name: String) throws -> Data {
    try Sealing.open(sealed, name: name, with: privateKey)
  }

  /// The machines anything can be sealed for.
  func sealableMachines() async throws -> Set<String> {
    Set(try await publicKeys().map(\.0))
  }

  private func publicKeys() async throws -> [(String, Curve25519.KeyAgreement.PublicKey)] {
    var keys: [(String, Curve25519.KeyAgreement.PublicKey)] = []
    for machine in try await library.machines() {
      guard case .text(let text)? = try await library.row("machines", id: machine.id)?.values["public_key"],
            let raw = Data(base64Encoded: text), let key = try? Curve25519.KeyAgreement.PublicKey(rawRepresentation: raw) else { continue }
      keys.append((machine.id, key))
    }
    return keys
  }

  // MARK: Subscriptions (this machine only)

  /// The marker kept for a subscription a harness owns (Claude's follows
  /// Claude Code); never a token.
  func subscription(_ provider: String) throws -> JSONValue? {
    guard let data = try store.read("sign-in/" + provider) else { return nil }
    return try JSONDecoder().decode(JSONValue.self, from: data)
  }

  func setSubscription(_ provider: String, _ credential: JSONValue?) throws {
    try store.write("sign-in/" + provider, try credential.map { try JSONEncoder().encode($0) })
  }

  // MARK: Local model servers

  typealias SavedModelServer = WovenLibrary.SavedModelServer

  private static func privateServers(in store: any SecretStore) throws -> [SavedModelServer] {
    guard let data = try store.read("local-model-servers") else { return [] }
    return try JSONDecoder().decode([SavedModelServer].self, from: data)
  }

  private static func savePrivate(_ servers: [SavedModelServer], in store: any SecretStore) throws {
    try store.write("local-model-servers", servers.isEmpty ? nil : try JSONEncoder().encode(servers))
  }

  /// A private LAN name may never resolve on the tailnet. Check less often
  /// over time and start again when the private list changes.
  func startSharingModelServers() {
    sharingServers?.cancel()
    sharingServers = Task { [weak self, library] in
      var delay = 60
      while !Task.isCancelled, !library.isRemoved, await self?.shareModelServers() == true {
        try? await Task.sleep(for: .seconds(delay))
        delay = min(900, delay * 2)
      }
    }
  }

  func stopSharingModelServers() {
    sharingServers?.cancel()
    sharingServers = nil
  }

  /// Run after the server starts. A DNS lookup or an unavailable private
  /// store must never delay listening. Retry while a short name is unresolved
  /// or a write failed, and never overwrite edits made during a lookup.
  func shareModelServers(lookup: @Sendable (String) async -> [String] = lookupIPv4) async -> Bool {
    do {
      let original = try Self.privateServers(in: store)
      var shared: [SavedModelServer] = []
      var retry = false
      for var entry in original {
        if !entry.server.isShared, shortModelServerHost(entry.server.url) != nil {
          entry.server.url = await modelServerAddress(entry.server.url, lookup: lookup)
          if !entry.server.isShared { retry = true }
        }
        if entry.server.isShared { shared.append(entry) }
      }
      guard !shared.isEmpty, !Task.isCancelled else { return retry }
      try await sharedServers.publish(shared) { [store] in try Self.privateServers(in: store) == original }
      // Retire only committed entries. A failed cleanup is safe to repeat.
      return try await sharedServers.update(including: { [store] in try Self.privateServers(in: store) }) { [store, retry] _, remaining in
        guard try Self.privateServers(in: store) == original else { return true }
        if remaining != original { try Self.savePrivate(remaining, in: store) }
        return retry
      }
    } catch {
      FileHandle.standardError.write(Data("woven-server: Could not share saved model servers. Will retry.\n".utf8))
      return true
    }
  }

  func localModelServers() async throws -> [SavedModelServer] {
    try await sharedServers.list(including: Self.privateServers(in: store))
  }

  func updateLocalModelServers<T: Sendable>(_ change: @escaping @Sendable (inout [SavedModelServer]) throws -> T) async throws -> T {
    let (result, privateChanged) = try await sharedServers.update(including: { [store] in
      try Self.privateServers(in: store)
    }) { [store] shared, original in
      var servers = shared + original
      let result = try change(&servers)
      // Leave unpublished entries in the private store until publish commits.
      let pending = Set(original.map(\.server.id))
      shared = servers.filter { $0.server.isShared && !pending.contains($0.server.id) }
      let local = servers.filter { !$0.server.isShared || pending.contains($0.server.id) }
      if local != original { try Self.savePrivate(local, in: store) }
      return (result, local != original)
    }
    if privateChanged {
      localModelServersChanged.send()
      if sharingServers != nil { startSharingModelServers() }
    }
    return result
  }

  /// Pi Durable gets the same limits as Settings. Keep incomplete models discoverable.
  func piLocalServers() async -> JSONValue {
    .array(((try? await localModelServers()) ?? []).map { saved in
      let server = saved.server
      func limits(_ kind: LocalModelServer.Limit) -> JSONValue {
        var values: [String: JSONValue] = [:]
        for model in server.models {
          values[model] = server.limit(kind, of: model).tokens.map { .integer(Int64($0)) }
        }
        return .object(values)
      }
      let names = server.models.map { model in (model, JSONValue.string(server.displayName(of: model))) }
      let reasoning = server.models.compactMap { model in server.reportedReasoning?[model].map { reported in
        var fields: [String: JSONValue] = ["efforts": .array(reported.efforts.map(JSONValue.string))]
        fields["defaultEffort"] = reported.defaultEffort.map(JSONValue.string)
        fields["defaultEnabled"] = reported.defaultEnabled.map(JSONValue.bool)
        fields["mandatory"] = reported.mandatory.map(JSONValue.bool)
        return (model, JSONValue.object(fields))
      } }
      return .object(["id": .string(server.id), "url": .string(server.url), "models": .array(server.models.map(JSONValue.string)),
                      "contextWindows": limits(.contextWindow), "maxOutputTokens": limits(.maxOutputTokens),
                      "names": .object(Dictionary(names, uniquingKeysWith: { first, _ in first })),
                      "reasoning": .object(Dictionary(reasoning, uniquingKeysWith: { first, _ in first }))])
    })
  }

  /// Pi Durable's chat settings on this machine: the synced setting
  /// `piDurable.<machineID>` when this machine keeps its own, else
  /// `piDurable`, with `defaultModel` from the defaults for new chats
  /// (`agentDefaults.piDurable[.<machineID>]`) and this machine's model servers.
  func piSettings() async -> JSONValue {
    guard var fields = await library.piDurableSettings() else { return .object([:]) }
    fields["localServers"] = await piLocalServers()
    return .object(fields)
  }

  /// How long a request for credentials waits for a harness with no token in hand.
  static let harnessPatience = 5.0

  /// Every credential Pi Durable and channels may use on this machine, in
  /// their shape: the API keys, the Claude marker (they run Claude Code with
  /// its own sign-in), and the ChatGPT and Grok access tokens Codex and Grok
  /// Build hold now, which they use without ever renewing. A token in hand is
  /// given at once. Without one, Codex and Grok Build are asked side by side
  /// for at most `harnessPatience`, but only for `wanted`, the provider the
  /// request is for, when it names one: a request for another never waits on a harness.
  func piCredentials(for wanted: String? = nil) async -> JSONValue {
    let harness = harness, patience = Self.harnessPatience
    func token(_ provider: HarnessCredentials.Provider) async -> HarnessCredentials.Token? {
      guard wanted == nil || wanted == provider.rawValue else { return await harness.current(provider, wait: false) }
      return await firstOf(seconds: patience, or: nil) { await harness.current(provider) }
    }
    async let chatGPT = token(.chatGPT)
    async let grok = token(.grok)
    var credentials: [String: JSONValue] = [:]
    for (provider, key) in (try? await apiKeys()) ?? [:] {
      credentials[provider] = .object(["type": .string("apiKey"), "key": .string(key)])
    }
    if let claude = (try? subscription(PiDurableRuntime.claude)) ?? nil { credentials[PiDurableRuntime.claude] = claude }
    for (provider, token) in [(HarnessCredentials.Provider.chatGPT, await chatGPT), (.grok, await grok)] {
      if let token { credentials[provider.rawValue] = token.piCredential }
    }
    for saved in (try? await localModelServers()) ?? [] {
      credentials[saved.server.id] = .object(["type": .string("apiKey"), "key": .string(saved.key)])
    }
    return .object(credentials)
  }
}
