import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// boat.dev's REST API, as much of it as a cloud workspace needs: create a
/// machine of a size, wait for it, publish its link port, run commands and
/// upload files on it, and resume and delete it. See
/// https://docs.boat.dev/api. Only a Mac's server uses it.
struct BoatClient: Sendable {
  struct Failure: Error, CustomStringConvertible {
    let description: String
    /// boat's HTTP status, or nil when boat could not be reached.
    var status: Int?

    /// Worth one more try with the same idempotency key: boat was not
    /// reached, failed on its side, timed out or asked to slow down.
    var isTransient: Bool { status.map { $0 >= 500 || $0 == 408 || $0 == 429 } ?? true }
  }

  /// The label every machine a cloud workspace runs on carries, set at
  /// create and out of reach of anything running on the machine.
  static let workspaceLabel = ("woven-matter", "workspace")

  /// A boat machine ("sandbox") as the API describes it.
  struct Sandbox: Sendable, Equatable {
    var id: String
    var state: String
    var labels: [String: String] = [:]

    /// Running and taking commands.
    var isRunning: Bool { ["ready", "idle", "running"].contains(state) }
    /// Stopped (archived), or on its way there, with its disk kept.
    var isStopped: Bool { ["archiving", "archived"].contains(state) }
    /// Made for a cloud workspace.
    var isWorkspace: Bool { labels[BoatClient.workspaceLabel.0] == BoatClient.workspaceLabel.1 }
  }

  /// What a command run there did.
  struct CommandResult: Sendable {
    var exitCode: Int
    var stdout: String
    var stderr: String
    var timedOut: Bool
  }

  let apiKey: String
  var base = URL(string: "https://boat.dev/api/v1")!
  var session: URLSession = .shared

  /// Creates a machine of `type` that never stops by itself. The reply comes
  /// while it is still being made; see `waitUntilRunning`. A retry with the
  /// same `idempotencyKey` gets the same machine, not a second one.
  func create(type: String, name: String, labels: [String: String], idempotencyKey: String) async throws -> Sandbox {
    let body: [String: Any] = ["type": type, "name": name, "labels": labels, "ttlSeconds": NSNull()]
    let reply = try await call("POST", "sandboxes", body: body, headers: ["Idempotency-Key": idempotencyKey])
    guard let sandbox = Self.sandbox(reply["sandbox"]) ?? Self.sandbox(reply) else {
      throw Failure(description: "boat did not describe the new machine.")
    }
    return sandbox
  }

  func sandbox(_ id: String) async throws -> Sandbox {
    let reply = try await call("GET", "sandboxes/\(try Self.plainID(id))")
    guard let sandbox = Self.sandbox(reply["sandbox"]) ?? Self.sandbox(reply) else {
      throw Failure(description: "boat did not describe machine \(id).")
    }
    return sandbox
  }

  /// Waits until the machine runs, for up to `timeout`.
  @discardableResult
  func waitUntilRunning(_ id: String, timeout: Duration = .seconds(300)) async throws -> Sandbox {
    let deadline = ContinuousClock.now + timeout
    while true {
      let current = try await sandbox(id)
      if current.isRunning { return current }
      if ["error", "failed", "deleted", "deleting"].contains(current.state) {
        throw Failure(description: "boat machine \(id) is \(current.state).")
      }
      guard ContinuousClock.now < deadline else { throw Failure(description: "boat machine \(id) is still \(current.state).") }
      try await Task.sleep(for: .seconds(2))
    }
  }

  /// Publishes `port` there at `https://<subdomain>-<port>.on.boat.dev`, open
  /// to anyone: what listens there must decide who it lets in. Returns the address.
  func publish(_ id: String, port: Int, title: String) async throws -> URL {
    let reply = try await call("POST", "sandboxes/\(try Self.plainID(id))/host",
                               body: ["port": port, "title": title, "public": true])
    let text = reply["url"] as? String ?? (reply["hostedPort"] as? [String: Any])?["url"] as? String
    guard let text, var parts = URLComponents(string: text), parts.scheme == "https", parts.host != nil else {
      throw Failure(description: "boat did not give an address for port \(port).")
    }
    // A public port needs no token; keep none in what is stored.
    parts.query = nil
    parts.fragment = nil
    guard let url = parts.url else { throw Failure(description: "boat gave an unusable address for port \(port).") }
    return url
  }

  /// Runs `command` with `sh` there as boat's own user. Waits up to `timeout`
  /// (at most 600 seconds).
  func run(_ id: String, command: String, environment: [String: String] = [:], timeout: Int = 600) async throws -> CommandResult {
    var body: [String: Any] = ["command": command, "timeoutSeconds": min(max(timeout, 1), 600)]
    if !environment.isEmpty { body["env"] = environment }
    // Commands sent while it starts wait up to a minute there, so the
    // request waits a little longer than the command may.
    let reply = try await call("POST", "sandboxes/\(try Self.plainID(id))/commands", body: body,
                               timeout: TimeInterval(min(max(timeout, 1), 600) + 90))
    return CommandResult(exitCode: reply["exitCode"] as? Int ?? -1, stdout: reply["stdout"] as? String ?? "",
                         stderr: reply["stderr"] as? String ?? "", timedOut: reply["timedOut"] as? Bool ?? false)
  }

  /// Uploads a file to `path` there (under /home/user or /tmp), through a
  /// one-time upload address.
  func upload(_ id: String, file: URL, to path: String) async throws {
    let request = try await uploadRequest(id, to: path)
    #if canImport(FoundationNetworking)
    try Self.check(try await session.upload(for: request, from: try Data(contentsOf: file)))
    #else
    try Self.check(try await session.upload(for: request, fromFile: file))
    #endif
  }

  /// Uploads `data` as a file to `path` there.
  func upload(_ id: String, data: Data, to path: String) async throws {
    let request = try await uploadRequest(id, to: path)
    try Self.check(try await session.upload(for: request, from: data))
  }

  private func uploadRequest(_ id: String, to path: String) async throws -> URLRequest {
    let reply = try await call("POST", "sandboxes/\(try Self.plainID(id))/files/upload-url", body: ["path": path])
    guard let text = reply["url"] as? String ?? reply["uploadUrl"] as? String, let target = URL(string: text),
          target.scheme == "https" else {
      throw Failure(description: "boat did not give an upload address.")
    }
    var request = URLRequest(url: target, timeoutInterval: 900)
    request.httpMethod = "PUT"
    request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
    return request
  }

  private static func check(_ uploaded: (Data, URLResponse)) throws {
    let (data, response) = uploaded
    let status = (response as? HTTPURLResponse)?.statusCode ?? 0
    guard (200..<300).contains(status) else {
      throw Failure(description: "Uploading to boat failed: \(Self.message(data) ?? "status \(status)")", status: status)
    }
  }

  /// Starts a stopped machine again; it boots, and enabled units start.
  func resume(_ id: String) async throws {
    _ = try await call("POST", "sandboxes/\(try Self.plainID(id))/resume", body: ["ttlSeconds": NSNull()])
  }

  /// Deletes the machine and its disk, for good. boat finishes on its own.
  /// One already gone is fine.
  func delete(_ id: String) async throws {
    let plain = try Self.plainID(id)
    do {
      _ = try await call("DELETE", "sandboxes/\(plain)", headers: ["X-Ascii-Confirm-Delete": plain])
    } catch let failure as Failure where failure.status == 404 {
      // Already gone.
    }
  }

  // MARK: Plumbing

  private func call(_ method: String, _ path: String, body: [String: Any]? = nil, headers: [String: String] = [:],
                    timeout: TimeInterval = 60) async throws -> [String: Any] {
    var request = URLRequest(url: base.appendingPathComponent(path), timeoutInterval: timeout)
    request.httpMethod = method
    request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
    request.setValue("application/json", forHTTPHeaderField: "Accept")
    for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
    if let body {
      request.setValue("application/json", forHTTPHeaderField: "Content-Type")
      request.httpBody = try JSONSerialization.data(withJSONObject: body)
    }
    let data: Data, response: URLResponse
    do {
      (data, response) = try await session.data(for: request)
    } catch {
      throw Failure(description: "Could not reach boat: \(error.localizedDescription)", status: nil)
    }
    let status = (response as? HTTPURLResponse)?.statusCode ?? 0
    guard (200..<300).contains(status) else {
      if status == 401 || status == 403 {
        // A key scoped to some machines is refused, not told, for one that is gone.
        throw Failure(description: "boat refused the API key for this (\(Self.message(data) ?? "status \(status)")). "
                        + "If the machine was deleted at boat, or the key covers only some machines, use a full-access key.",
                      status: status)
      }
      throw Failure(description: "boat answered \(status): \(Self.message(data) ?? "no details")", status: status)
    }
    if data.isEmpty { return [:] }
    return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
  }

  /// boat's error code and message, from `{"error": {"code", "message"}}` or a flat one.
  private static func message(_ data: Data) -> String? {
    guard let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
      let text = String(decoding: data.prefix(300), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
      return text.isEmpty ? nil : text
    }
    let error = object["error"] as? [String: Any] ?? object
    let code = error["code"] as? String
    let text = error["message"] as? String ?? object["message"] as? String
    return [code, text].compactMap { $0 }.joined(separator: ": ").nilIfEmpty
  }

  private static func sandbox(_ value: Any?) -> Sandbox? {
    guard let object = value as? [String: Any], let id = object["id"] as? String else { return nil }
    return Sandbox(id: id, state: object["state"] as? String ?? "",
                   labels: (object["labels"] as? [String: Any] ?? [:]).compactMapValues { $0 as? String })
  }

  /// A machine id goes into a path and a unit file, so only letters, digits, `_` and `-`.
  static func plainID(_ id: String) throws -> String {
    guard !id.isEmpty, id.count <= 64, LinuxInstall.isPlain(id, extra: "_-") else {
      throw Failure(description: "\(id) is not a boat machine id.")
    }
    return id
  }
}
