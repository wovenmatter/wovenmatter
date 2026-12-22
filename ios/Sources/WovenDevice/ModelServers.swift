import CryptoKit
import Foundation
import MobileInference
import WovenLibrary
import WovenProtocol
import WovenServerCore

/// The device shares model servers with the machines it syncs with. Only its
/// private key lives in the Keychain. Other provider sign-ins remain local.
actor ModelServers: InferenceCredentialReading {
  static let prefix = "local-server-"
  private let library: Library
  private let credentials: any InferenceCredentialWriting
  private var opening: Task<SharedModelServers, any Error>?

  init(library: Library, credentials: any InferenceCredentialWriting) {
    self.library = library
    self.credentials = credentials
  }

  /// A locked or unavailable Keychain must not prevent the library opening.
  /// Share a single attempt between readers and retry after a failure.
  func open() async throws -> SharedModelServers {
    if let opening { return try await opening.value }
    let task = Task { try await prepare() }
    opening = task
    do { return try await task.value }
    catch {
      opening = nil
      throw ProtocolError(.failed, "Couldn’t open the model server keys. Unlock this device and try again.")
    }
  }

  private func prepare() async throws -> SharedModelServers {
    let account = "model-servers/" + library.machineID
    let key: Curve25519.KeyAgreement.PrivateKey
    if let stored = try await credentials.read(connectionID: account), let bytes = Data(base64Encoded: stored) {
      key = try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: bytes)
    } else {
      key = Curve25519.KeyAgreement.PrivateKey()
      try await credentials.save(key.rawRepresentation.base64EncodedString(), connectionID: account)
    }
    let shared = try await SharedModelServers.open(library: library, privateKey: key)
    try await publishSavedServers(to: shared)
    shared.watch()
    return shared
  }

  func forgetPrivateKey() async {
    try? await credentials.remove(connectionID: "model-servers/" + library.machineID)
  }

  private func publishSavedServers(to shared: SharedModelServers) async throws {
    let file = library.folder.appendingPathComponent("model-servers.json")
    // An unreadable old catalog must not block new or synced servers.
    guard let data = try? Data(contentsOf: file),
          let saved = try? JSONDecoder().decode([LocalModelServer].self, from: data) else { return }
    for var server in saved where server.id.hasPrefix(Self.prefix) && UUID(uuidString: String(server.id.dropFirst(Self.prefix.count))) != nil {
      if let base = modelServerBase(server.url), tailnetModelURL(base) != nil,
         let secret = try await credentials.read(connectionID: server.id), !secret.isEmpty {
        server.url = base
        try await shared.publish([SavedModelServer(server: server, key: secret)])
      }
      try await credentials.remove(connectionID: server.id)
    }
    try? FileManager.default.removeItem(at: file)
  }

  func list() async -> [LocalModelServer] {
    (try? await open().list().map(\.server)) ?? []
  }

  func read(connectionID: String) async throws -> String? {
    try await open().list().first { $0.server.id == connectionID }?.key
  }

  func connect(url address: String, key: String, replacing: String?,
               transport: any InferenceHTTPTransport) async throws -> LocalModelServer {
    let shared = try await open()
    let saved = try await shared.list()
    @Sendable func previous(in servers: [SavedModelServer]) throws -> SavedModelServer? {
      if let replacing {
        guard let entry = servers.first(where: { $0.server.id == replacing }) else {
          throw ProtocolError(.notFound, "That model server is no longer connected.")
        }
        return entry
      }
      guard servers.count < LocalModelServer.maximumServers else {
        throw ProtocolError(.badRequest, "You can connect up to \(LocalModelServer.maximumServers) local model servers.")
      }
      return nil
    }
    let original = try previous(in: saved)
    let address = original?.server.url ?? address.trimmingCharacters(in: .whitespacesAndNewlines)
    guard let trimmed = modelServerBase(await modelServerAddress(address)), tailnetModelURL(trimmed) != nil else {
      throw ProtocolError(.badRequest, "Use the model server's Tailscale address and port, with a path ending in /v1.")
    }
    let entered = key.trimmingCharacters(in: .whitespacesAndNewlines)
    let secret = entered.isEmpty ? original?.key ?? "" : entered
    guard !secret.isEmpty, secret.utf8.count < 65536, !secret.contains("\r"), !secret.contains("\n") else {
      throw ProtocolError(.badRequest, "Enter the server API key.")
    }
    let id = replacing ?? Self.prefix + UUID().uuidString.lowercased()
    let checked = try await Self.models(at: trimmed, id: id, key: secret, transport: transport)
    return try await shared.update { servers in
      let current = try previous(in: servers)
      guard current?.key == original?.key else {
        throw ProtocolError(.badRequest, "The server key changed during the check. Check again.")
      }
      var server = checked
      server.contextWindows = current?.server.contextWindows
      server.maxOutputTokens = current?.server.maxOutputTokens
      servers.removeAll { $0.server.id == id }
      servers.append(SavedModelServer(server: server, key: secret))
      return server
    }
  }

  func remove(_ id: String) async throws {
    try await open().update { $0.removeAll { $0.server.id == id } }
  }

  /// Read the same catalog fields as Pi Durable's desktop probe.
  private static func models(at base: String, id: String, key: String, transport: any InferenceHTTPTransport) async throws -> LocalModelServer {
    guard let url = URL(string: base + "/models") else { throw ProtocolError(.badRequest, "That is not a server address.") }
    var request = URLRequest(url: url)
    request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
    request.timeoutInterval = 20
    var body = ""
    var status = 0
    do {
      for try await event in try await transport.stream(request) {
        switch event {
        case .response(let code): status = code
        case .line(let line): body += line + "\n"
        }
      }
    } catch {
      throw ProtocolError(.failed, "The server could not be reached. Check the address, the server and Tailscale.")
    }
    if [401, 403].contains(status) { throw ProtocolError(.failed, "The server rejected this API key.") }
    guard (200..<300).contains(status) else { throw ProtocolError(.failed, "The server answered HTTP \(status) for /models.") }
    let listed = (try? JSONDecoder().decode(JSONValue.self, from: Data(body.utf8)))?["data"]?.array ?? []
    var ids: [String] = [], seen = Set<String>()
    var windows: [String: JSONValue] = [:], outputs: [String: JSONValue] = [:]
    var names: [String: JSONValue] = [:], reasoning: [String: JSONValue] = [:]
    func smallest(_ values: [JSONValue?]) -> JSONValue? {
      values.compactMap { $0?.int }.filter(LocalModelServer.Limit.range.contains).min().map { .integer(Int64($0)) }
    }
    for entry in listed {
      guard let model = entry["id"]?.string, !model.isEmpty, model.utf16.count <= 256, seen.insert(model).inserted else { continue }
      ids.append(model)
      let top = entry["top_provider"], meta = entry["meta"]
      windows[model] = smallest([entry["loaded_context_length"], entry["max_model_len"], entry["context_length"],
                                 entry["context_window"], top?["context_length"], meta?["n_ctx"]])
      outputs[model] = smallest([entry, top, meta].flatMap { [$0?["max_output_tokens"], $0?["max_completion_tokens"], $0?["max_new_tokens"]] })
      names[model] = entry["name"]
      if let info = entry["reasoning"] {
        reasoning[model] = .object(["efforts": info["supported_efforts"] ?? .null, "defaultEffort": info["default_effort"] ?? .null,
                                    "defaultEnabled": info["default_enabled"] ?? .null, "mandatory": info["mandatory"] ?? .null])
      }
    }
    guard !ids.isEmpty, ids.count <= 1000 else { throw ProtocolError(.failed, "The server did not list a usable model.") }
    return LocalModelServer(id: id, url: base, models: ids, verifiedAt: Date(),
                            reportedContextWindows: reportedLimits(.object(windows), models: ids),
                            reportedMaxOutputTokens: reportedLimits(.object(outputs), models: ids),
                            reportedNames: reportedNames(.object(names), models: ids),
                            reportedReasoning: reportedReasoning(.object(reasoning), models: ids))
  }
}
