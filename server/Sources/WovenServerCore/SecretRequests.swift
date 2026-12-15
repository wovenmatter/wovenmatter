import Foundation
import WovenProtocol

/// The session owns prompt lifetimes and single-use tickets. Only a machine
/// supplies a destination, performs a file write or applies a reference.
package protocol SecretDelivery: Sendable {
  var target: SecretTarget { get }
  var localOnly: Bool { get }
  func deliverFiles(_ values: [String: String]) throws -> [String: JSONValue]?
  func apply(_ value: String) async throws
}

/// No certificate bytes or passwords in the retry cache.
package enum SecretTarget: Equatable, Sendable {
  case certificate(String, Data)
  case gateway(GatewayServer, String, String?, Bool)
  case files(Bool)
}

struct SecretIdentity: Equatable, Sendable {
  let card: SecretCard
  let target: SecretTarget
}

struct SecretTicket: Sendable {
  let destination: any SecretDelivery
  let value: String
  let expires: ContinuousClock.Instant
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
  let destination: any SecretDelivery
  let timer: Task<Void, Never>
  let retryKey: String
  var calls: [UUID: SecretCall] = [:]
}
