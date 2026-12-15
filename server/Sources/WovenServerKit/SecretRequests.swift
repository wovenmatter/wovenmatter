import Foundation
#if os(Linux)
import Glibc
import Crypto
#else
import Darwin
import CryptoKit
#endif
import WovenProtocol
#if canImport(Security)
import Security
#endif

/// A capability is bound before asking. No call can turn a reference into a
/// file or change where it goes. Nothing here is encoded by a runtime.
enum SecretDestination: Sendable {
  case files(URL, multiple: Bool)
  case gateway(GatewayStore, GatewayServer, origin: String, field: String?, bearer: Bool)
  case certificate(String, Data)

  var localOnly: Bool {
    if case .gateway = self { return true }
    return false
  }

  var disclosure: String {
    switch self {
    case .files:
      return "Kept out of chat, in private files this agent’s commands can read for 24 hours."
    case .gateway(_, let server, let origin, let field, let bearer):
      let display: String
      switch server.transport {
      case .command(let program, _, _): display = program
      case .http: display = String(origin.dropFirst(4))
      }
      return "Approve on this Mac only. One use to save \(bearer ? "Bearer " : "")\(field ?? "OAuth client secret") for \(server.name) (\(display)) in MCP Gateway. Saved credentials sync encrypted across your devices."
    case .certificate(let path, _):
      return "Kept out of chat. One use to import \(path) into the login Keychain."
    }
  }

  func apply(_ value: String) async throws {
    switch self {
    case .gateway(let store, let server, let origin, let field, let bearer):
      try await store.applySecret(to: server, origin: origin, field: field, value: (bearer ? "Bearer " : "") + value)
    case .certificate(_, let bytes):
      #if canImport(Security)
      let options = [kSecImportExportPassphrase as String: value]
      var items: CFArray?
      guard SecPKCS12Import(bytes as CFData, options as CFDictionary, &items) == errSecSuccess else {
        throw ToolFailure("Keychain could not import the certificate. Check the file and password.")
      }
      #else
      throw ToolFailure("Keychain import requires a Mac.")
      #endif
    case .files: throw ToolFailure("Files have no reference.")
    }
  }
}

struct SecretTicket: Sendable {
  let destination: SecretDestination
  let value: String
  let expires: ContinuousClock.Instant
}

/// Keep no certificate bytes or password in the retry cache.
struct SecretIdentity: Equatable, Sendable {
  let card: SecretCard
  private enum Target: Equatable {
    case certificate(String, Data)
    case gateway(GatewayServer, String, String?, Bool)
    case files(Bool)
  }
  private let target: Target

  init(_ card: SecretCard, _ destination: SecretDestination) {
    self.card = card
    switch destination {
    case .certificate(let path, let bytes): target = .certificate(path, Data(SHA256.hash(data: bytes)))
    case .gateway(_, let server, let origin, let field, let bearer): target = .gateway(server, origin, field, bearer)
    case .files(_, let multiple): target = .files(multiple)
    }
  }
}

struct SecretCall {
  let continuation: CheckedContinuation<[String: JSONValue], Never>
  let deadline: Task<Void, Never>

  func finish(_ result: [String: JSONValue]) {
    deadline.cancel()
    continuation.resume(returning: result)
  }
}

struct SecretWaiter {
  let identity: SecretIdentity
  let destination: SecretDestination
  let timer: Task<Void, Never>
  let retryKey: String
  var calls: [UUID: SecretCall] = [:]
}

enum SecretFiles {
  static let lifetime: TimeInterval = 86400

  /// A private directory outside every workspace, with a fresh random
  /// filename per value. No agent-provided component enters a path.
  static func write(_ values: [String: String], in directory: URL) throws -> [String: JSONValue] {
    let fm = FileManager.default
    try fm.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    let attributes = try fm.attributesOfItem(atPath: directory.path)
    guard attributes[.type] as? FileAttributeType == .typeDirectory,
          attributes[.posixPermissions] as? Int == 0o700 else { throw ToolFailure("Private folder unavailable.") }
    #if os(macOS)
    var folder = directory
    var resourceValues = URLResourceValues()
    resourceValues.isExcludedFromBackup = true
    try folder.setResourceValues(resourceValues)
    #endif
    var files = [String: JSONValue]()
    do {
      for (name, value) in values {
        let file = directory.appendingPathComponent(UUID().uuidString)
        let fd = open(file.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw ToolFailure("Could not create private file.") }
        files[name] = .string(file.path)
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        try handle.write(contentsOf: Data(value.utf8))
        try handle.close()
        expire(file, after: lifetime)
      }
      return files
    } catch {
      for path in files.values.compactMap(\.string) { unlink(path) }
      throw error
    }
  }

  static func resume(in directory: URL) {
    let fm = FileManager.default
    guard let attributes = try? fm.attributesOfItem(atPath: directory.path),
          attributes[.type] as? FileAttributeType == .typeDirectory,
          let files = try? fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) else { return }
    for file in files where UUID(uuidString: file.lastPathComponent) != nil {
      let created = (try? fm.attributesOfItem(atPath: file.path)[.creationDate] as? Date) ?? .distantPast
      expire(file, after: min(lifetime, lifetime + created.timeIntervalSinceNow))
    }
  }

  private static func expire(_ file: URL, after seconds: Double) {
    if seconds <= 0 { unlink(file.path); return }
    Task {
      try? await Task.sleep(for: .seconds(seconds))
      unlink(file.path)
    }
  }
}

extension SessionManager {
  func secretDestination(_ input: Arguments, fields: inout [SecretCard.Field]) async throws -> SecretDestination {
    let path = input.optionalString("certificatePath")
    let server = input.optionalString("gatewayServer")
    guard server != nil || (input["gatewayField"] == nil && input["bearer"] == nil) else {
      throw ToolFailure("Gateway options need a server.")
    }
    switch input.optionalString("delivery") ?? "secretRef" {
    case "file":
      guard path == nil, server == nil else { throw ToolFailure("File delivery cannot target a reference consumer.") }
      if let supplied = input["fields"] {
        guard let array = supplied.array, (1...8).contains(array.count) else { throw ToolFailure("Give one to eight fields.") }
        fields = try array.map { item in
          guard let name = item["name"]?.string, name.range(of: "^[A-Za-z][A-Za-z0-9_]{0,31}$", options: .regularExpression) != nil,
                let label = item["label"]?.string, (1...100).contains(label.count) else { throw ToolFailure("Check field names and labels.") }
          return SecretCard.Field(name: name, label: label, optional: item["optional"]?.bool ?? false)
        }
        guard Set(fields.map(\.name)).count == fields.count else { throw ToolFailure("Use unique field names.") }
      }
      return .files(privateFiles, multiple: input["fields"] != nil)
    case "secretRef":
      guard input["fields"] == nil, (path == nil) != (server == nil) else {
        throw ToolFailure("Choose one destination, certificatePath or gatewayServer. Multiple fields require file delivery.")
      }
      if let path {
        #if canImport(Security)
        let file = URL(fileURLWithPath: path)
        guard path.hasPrefix("/"), ["p12", "pfx"].contains(file.pathExtension.lowercased()),
              let attrs = try? FileManager.default.attributesOfItem(atPath: path),
              attrs[.type] as? FileAttributeType == .typeRegular, let size = attrs[.size] as? Int, size <= 8_388_608,
              let bytes = try? Data(contentsOf: file), !bytes.isEmpty else { throw ToolFailure("Give a readable PKCS#12 file.") }
        return .certificate(path, bytes)
        #else
        throw ToolFailure("Keychain import requires a Mac.")
        #endif
      }
      guard let server, let store = gateway?.store, let target = await store.server(server) else {
        throw ToolFailure("Choose an existing MCP gateway server.")
      }
      let field = input.optionalString("gatewayField")
      if let field {
        guard target.transport.values.contains(where: { $0.name == field && $0.isSecret }) else {
          throw ToolFailure("Choose an existing secret field.")
        }
      } else if target.clientID?.isEmpty != false { throw ToolFailure("This server has no OAuth client.") }
      if input.bool("bearer") == true {
        guard field != nil, case .http = target.transport else { throw ToolFailure("Bearer requires an HTTP header.") }
      }
      return .gateway(store, target, origin: GatewayStore.origin(of: target.transport), field: field,
                      bearer: input.bool("bearer") == true)
    default: throw ToolFailure("Choose secretRef or file.")
    }
  }
}
