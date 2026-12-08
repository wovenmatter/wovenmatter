import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import Synchronization
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// HTTP for the gateway, on one session so connections are reused: a
/// response's status and headers as soon as they come, then its body as it
/// streams. Redirects are never followed, so a token or secret goes only to
/// the address it was meant for. Streams with a delegate because
/// `URLSession.bytes(for:)` is not on Linux.
final class GatewayHTTP: NSObject, URLSessionDataDelegate, @unchecked Sendable {
  static let shared = GatewayHTTP()

  struct Response: Sendable {
    var status: Int
    /// Header names in lowercase.
    var headers: [String: String]
    var body: AsyncThrowingStream<Data, any Error>

    func header(_ name: String) -> String? { headers[name.lowercased()] }

    /// The whole body, or nil once it passes `limit` bytes.
    func data(limit: Int = 256 * 1024) async throws -> Data? {
      var collected = Data()
      for try await chunk in body {
        collected.append(chunk)
        if collected.count > limit { return nil }
      }
      return collected
    }
  }

  private struct Pending {
    var opened: CheckedContinuation<Response, any Error>?
    var stream: AsyncThrowingStream<Data, any Error>?
    var body: AsyncThrowingStream<Data, any Error>.Continuation
  }

  private let pending = Mutex<[Int: Pending]>([:])
  private var session: URLSession!

  override private init() {
    super.init()
    let configuration = URLSessionConfiguration.ephemeral
    configuration.httpShouldSetCookies = false
    configuration.httpCookieAcceptPolicy = .never
    configuration.urlCache = nil
    configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
    configuration.timeoutIntervalForRequest = 3600
    configuration.timeoutIntervalForResource = 365 * 86_400
    // Each open chat holds a stream to each server; a server on this machine
    // speaks HTTP/1.1, one connection each, so the default 6 would starve.
    configuration.httpMaximumConnectionsPerHost = 1024
    session = URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
  }

  /// Sends `request` and returns once the response's headers are in.
  /// `timeout` is how long it may go without a byte. The body stream ends
  /// with the response; cancelling the calling task, or dropping the body,
  /// cancels the request.
  static func send(_ request: URLRequest, timeout: TimeInterval = 30) async throws -> Response {
    try await shared.send(request, timeout: timeout)
  }

  private func send(_ request: URLRequest, timeout: TimeInterval) async throws -> Response {
    var request = request
    request.timeoutInterval = timeout
    let task = session.dataTask(with: request)
    let id = task.taskIdentifier
    return try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { continuation in
        let (stream, body) = AsyncThrowingStream<Data, any Error>.makeStream()
        body.onTermination = { _ in task.cancel() }
        pending.withLock { $0[id] = Pending(opened: continuation, stream: stream, body: body) }
        // Cancelled before it was waiting: the handler below found nothing to end.
        if Task.isCancelled { return stop(task) }
        task.resume()
      }
    } onCancel: {
      self.stop(task)
    }
  }

  /// Cancels a request and ends its wait and body itself, so a cancel that
  /// races its start still ends it.
  private func stop(_ task: URLSessionTask) {
    task.cancel()
    let stopped = pending.withLock { $0.removeValue(forKey: task.taskIdentifier) }
    stopped?.opened?.resume(throwing: CancellationError())
    stopped?.body.finish(throwing: CancellationError())
  }

  /// A JSON object, as small metadata and token answers are.
  static func json(_ request: URLRequest, timeout: TimeInterval = 15) async throws -> (status: Int, body: [String: Any]?, headers: [String: String]) {
    var request = request
    request.setValue("application/json", forHTTPHeaderField: "Accept")
    let response = try await send(request, timeout: timeout)
    let data = try await response.data()
    let object = data.flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String: Any]
    return (response.status, object, response.headers)
  }

  /// Hands over the response once its headers are known, once.
  private func open(_ task: URLSessionTask) {
    let taken = pending.withLock { all -> (CheckedContinuation<Response, any Error>, AsyncThrowingStream<Data, any Error>)? in
      guard let opened = all[task.taskIdentifier]?.opened, let stream = all[task.taskIdentifier]?.stream else { return nil }
      all[task.taskIdentifier]?.opened = nil
      all[task.taskIdentifier]?.stream = nil
      return (opened, stream)
    }
    guard let (continuation, stream) = taken else { return }
    let http = task.response as? HTTPURLResponse
    var headers: [String: String] = [:]
    for (key, value) in http?.allHeaderFields ?? [:] {
      if let key = key as? String, let value = value as? String { headers[key.lowercased()] = value }
    }
    continuation.resume(returning: Response(status: http?.statusCode ?? 0, headers: headers, body: stream))
  }

  #if canImport(Darwin)
  func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                  completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void) {
    completionHandler(.allow)
    open(dataTask)
  }

  func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                  newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
    completionHandler(nil)
  }
  #else
  func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                  completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
    completionHandler(.allow)
    open(dataTask)
  }

  func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                  newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
    completionHandler(nil)
  }
  #endif

  func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
    open(dataTask)
    let body = pending.withLock { $0[dataTask.taskIdentifier]?.body }
    body?.yield(data)
  }

  func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
    if error == nil { open(task) }
    let finished = pending.withLock { $0.removeValue(forKey: task.taskIdentifier) }
    guard let finished else { return }
    if let error {
      finished.opened?.resume(throwing: error)
      finished.body.finish(throwing: error)
    } else {
      finished.body.finish()
    }
  }
}

/// Where the gateway may send a credential: HTTPS anywhere, plain HTTP only
/// to this machine's own addresses. An address with a user or password is
/// refused, since it would carry a credential of its own.
func gatewayCredentialDestination(_ text: String) -> URL? {
  guard let url = URL(string: text), let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
        components.user == nil, components.password == nil, let host = components.host, !host.isEmpty else { return nil }
  switch components.scheme?.lowercased() {
  case "https": return url
  case "http": return isLoopbackHost(host) ? url : nil
  default: return nil
  }
}

/// `localhost` and its names, an IPv4 loopback address (127.x.x.x), or `::1`;
/// never a DNS name that merely starts with `127.`.
func isLoopbackHost(_ host: String) -> Bool {
  let bare = host.hasPrefix("[") ? String(host.dropFirst().dropLast()) : host
  let lower = bare.lowercased()
  if lower == "localhost" || lower.hasSuffix(".localhost") { return true }
  var v4 = in_addr()
  if inet_pton(AF_INET, bare, &v4) == 1 { return bare.hasPrefix("127.") }
  var v6 = in6_addr()
  if inet_pton(AF_INET6, bare, &v6) == 1 { return withUnsafeBytes(of: &v6) { Array($0) } == Array(repeating: 0, count: 15) + [1] }
  return false
}
