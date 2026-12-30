import Foundation
import WovenProtocol

/// The asking chat owns prompt lifetimes and single-use tickets. Only a machine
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
  /// The channel turn that asked.
  let turn: UUID?
  var calls: [UUID: SecretCall] = [:]
}

/// The private cards one chat has open, and the references it may still use.
/// Values live only here, in memory.
package struct SecretDesk {
  fileprivate var waiters: [String: SecretWaiter] = [:]
  fileprivate var tickets: [String: SecretTicket] = [:]
  fileprivate var results: [String: (identity: SecretIdentity, turn: UUID?, result: [String: JSONValue])] = [:]

  package init() {}

  /// `promptID` is an open private card, which only the private route answers.
  package func holds(_ promptID: String) -> Bool { waiters[promptID] != nil }

  package mutating func dropReferences() { tickets.removeAll() }
}

/// A chat that can ask the person for a secret: a session (`SessionHost`) or
/// one conversation of a channel. The card, its retries, its timer and its
/// one-use references work the same in both.
package protocol SecretKeeper: Actor {
  var secrets: SecretDesk { get set }
  /// A card may open: in `turn`, for a channel's chat, else in the running turn.
  func takesSecrets(in turn: UUID?) -> Bool
  /// The chat is still there to use a reference it holds.
  var usesSecrets: Bool { get }
  /// The lane every entry point takes, one at a time.
  func enter() async
  func leave()
  /// Shows a card, or takes it away.
  func secretAsked(_ prompt: Prompt)
  func secretSettled(_ promptID: String)
}

extension SecretKeeper {
  /// Each tool invocation waits less than the transport timeout. The card
  /// survives a pending result so a retry joins it without asking twice.
  package func requestSecret(card: SecretCard, destination: any SecretDelivery, timeout: Int,
                     retryKey: String?, turn: UUID? = nil, wait: Duration = .seconds(40)) async throws -> [String: JSONValue] {
    await enter()
    guard takesSecrets(in: turn), !Task.isCancelled else {
      leave()
      return ["status": .string("cancelled")]
    }
    let key = retryKey ?? UUID().uuidString
    let identity = SecretIdentity(card: card, target: destination.target)
    let id: String
    if let previous = secrets.results[key], previous.turn == turn {
      leave()
      guard previous.identity == identity else { throw ToolFailure("Retry with the original request.") }
      return previous.result
    } else if let pending = secrets.waiters.first(where: { $0.value.retryKey == key && $0.value.turn == turn }) {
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
      secrets.waiters[id] = SecretWaiter(identity: identity, destination: destination, timer: timer, retryKey: key, turn: turn)
      secretAsked(prompt)
    }
    let callID = UUID()
    return await withTaskCancellationHandler {
      await withCheckedContinuation { continuation in
        let deadline = Task { [weak self] in
          do { try await Task.sleep(for: wait) } catch { return }
          await self?.detachSecretCall(id, callID: callID, cancelled: false)
        }
        secrets.waiters[id]?.calls[callID] = SecretCall(continuation: continuation, deadline: deadline)
        leave()
      }
    } onCancel: {
      Task { await self.detachSecretCall(id, callID: callID, cancelled: true) }
    }
  }

  private func detachSecretCall(_ id: String, callID: UUID, cancelled: Bool) async {
    await enter()
    defer { leave() }
    guard let key = secrets.waiters[id]?.retryKey,
          let call = secrets.waiters[id]?.calls.removeValue(forKey: callID) else { return }
    call.finish(["status": .string(cancelled ? "cancelled" : "pending"), "clientRequestId": .string(key)])
    if cancelled, secrets.waiters[id]?.calls.isEmpty == true {
      finishSecret(id, ["status": .string("cancelled")])
    }
  }

  private func cancelSecret(_ id: String, status: String) async {
    await enter()
    defer { leave() }
    finishSecret(id, ["status": .string(status)])
  }

  package func finishSecret(_ id: String, _ result: [String: JSONValue]) {
    guard let waiter = secrets.waiters.removeValue(forKey: id) else { return }
    waiter.timer.cancel()
    secretSettled(id)
    secrets.results[waiter.retryKey] = (waiter.identity, waiter.turn, result)
    for call in waiter.calls.values { call.finish(result) }
  }

  package func submitSecret(_ promptID: String, values submitted: [String: String], local: Bool) async throws {
    await enter()
    defer { leave() }
    guard let waiter = secrets.waiters[promptID] else {
      throw ProtocolError(.notFound, "This request has closed.")
    }
    let fields = waiter.identity.card.fields
    let values = submitted.filter { !$0.value.isEmpty }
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
      secrets.tickets[ref] = SecretTicket(destination: waiter.destination, value: value, expires: expires)
      Task { [weak self] in
        try? await Task.sleep(until: expires, clock: .continuous)
        await self?.expireSecret(ref)
      }
      result["secretRef"] = .string(ref)
    }
    finishSecret(promptID, result)
  }

  private func expireSecret(_ ref: String) { secrets.tickets[ref] = nil }

  package func useSecret(_ ref: String) async throws {
    guard let ticket = secrets.tickets.removeValue(forKey: ref), ticket.expires > .now, usesSecrets else {
      throw ToolFailure("This secret is unavailable or already used.")
    }
    try await ticket.destination.apply(ticket.value)
  }

  /// Closes every card, or those of the turns that `ended`, as when the turn that asked ends.
  package func clearSecrets(where ended: (UUID?) -> Bool = { _ in true }) {
    for (id, waiter) in secrets.waiters where ended(waiter.turn) { finishSecret(id, ["status": .string("cancelled")]) }
    secrets.results = secrets.results.filter { !ended($0.value.turn) }
  }
}
