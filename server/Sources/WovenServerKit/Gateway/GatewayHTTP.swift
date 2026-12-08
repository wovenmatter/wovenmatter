import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import Synchronization

/// HTTP for the gateway: a response's status and headers as soon as they
/// come, then its body as it streams. Redirects are never followed, so a
/// token or secret goes only to the address it was meant for. Streams with
/// a delegate because `URLSession.bytes(for:)` is not on Linux.
enum GatewayHTTP {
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

  struct Failure: Error, CustomStringConvertible {
    var description: String
  }

  /// Sends `request` and returns once the response's headers are in. The
  /// body stream ends with the response; cancelling the task reading it, or
  /// dropping it, cancels the request.
  static func send(_ request: URLRequest, timeout: TimeInterval = 30) async throws -> Response {
    var request = request
    request.timeoutInterval = timeout
    let configuration = URLSessionConfiguration.ephemeral
    configuration.httpShouldSetCookies = false
    configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
    configuration.timeoutIntervalForRequest = timeout
    configuration.timeoutIntervalForResource = 365 * 86_400
    let reader = Reader()
    let session = URLSession(configuration: configuration, delegate: reader, delegateQueue: nil)
    let task = session.dataTask(with: request)
    return try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { continuation in
        reader.start(continuation: continuation, task: task, session: session)
        task.resume()
      }
    } onCancel: {
      task.cancel()
    }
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

  private final class Reader: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private struct State {
      var opened: CheckedContinuation<Response, any Error>?
      var stream: AsyncThrowingStream<Data, any Error>?
      var body: AsyncThrowingStream<Data, any Error>.Continuation?
    }
    private let state = Mutex(State())

    func start(continuation: CheckedContinuation<Response, any Error>, task: URLSessionTask, session: URLSession) {
      let (stream, body) = AsyncThrowingStream<Data, any Error>.makeStream()
      body.onTermination = { _ in
        task.cancel()
        session.invalidateAndCancel()
      }
      state.withLock {
        $0.opened = continuation
        $0.stream = stream
        $0.body = body
      }
    }

    /// The continuation waiting for the response, taken once.
    private func takeOpened() -> (CheckedContinuation<Response, any Error>, AsyncThrowingStream<Data, any Error>)? {
      state.withLock { state in
        guard let opened = state.opened, let stream = state.stream else { return nil }
        state.opened = nil
        state.stream = nil
        return (opened, stream)
      }
    }

    /// Hands over the response once its headers are known: at its first
    /// bytes or, for one with no body, when it ends.
    private func open(_ task: URLSessionTask) {
      guard let (continuation, stream) = takeOpened() else { return }
      let http = task.response as? HTTPURLResponse
      var headers: [String: String] = [:]
      for (key, value) in http?.allHeaderFields ?? [:] {
        if let key = key as? String, let value = value as? String { headers[key.lowercased()] = value }
      }
      continuation.resume(returning: Response(status: http?.statusCode ?? 0, headers: headers, body: stream))
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
      open(dataTask)
      _ = state.withLock { $0.body?.yield(data) }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
      if let error, let (continuation, _) = takeOpened() {
        continuation.resume(throwing: error)
      } else if error == nil {
        open(task)
      }
      state.withLock {
        if let error { $0.body?.finish(throwing: error) } else { $0.body?.finish() }
        $0.body = nil
      }
      session.finishTasksAndInvalidate()
    }

    #if canImport(Darwin)
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
      completionHandler(nil)
    }
    #else
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
      completionHandler(nil)
    }
    #endif
  }
}

/// Where the gateway may send a credential: HTTPS anywhere, plain HTTP only
/// to this machine. An address with a user or password is refused, since it
/// would carry a credential of its own.
func gatewayCredentialDestination(_ text: String) -> URL? {
  guard let url = URL(string: text), let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
        components.user == nil, components.password == nil, let host = components.host, !host.isEmpty else { return nil }
  switch components.scheme?.lowercased() {
  case "https": return url
  case "http":
    let bare = host.hasPrefix("[") ? String(host.dropFirst().dropLast()) : host
    let loopback = bare == "localhost" || bare.hasSuffix(".localhost") || bare.hasPrefix("127.") || bare == "::1"
    return loopback ? url : nil
  default: return nil
  }
}
