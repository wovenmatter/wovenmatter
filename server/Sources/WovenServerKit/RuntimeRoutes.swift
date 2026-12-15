import Foundation
import Synchronization
import WovenProtocol

/// Requests about the runtimes on this machine and Pi Durable's sign-ins.
func registerRuntimes(_ router: inout Router, sessions: SessionManager, secrets: Secrets) {
  let flows = SignInFlows()

  registerRuntimeList(&router, sessions: sessions, name: { Harness.named($0)?.displayName ?? $0.rawValue },
                      latestRelease: latestRelease)

  router.on(ListSignIns.self) { _, _ in
    guard let pi = await sessions.runtime(.piDurable) as? PiDurableRuntime else { return [] }
    guard let list = await pi.signIns() else { throw ProtocolError(.failed, "Pi Durable could not list its providers.") }
    return list
  }
  router.on(ListProviderModels.self) { request, _ in
    guard let pi = await sessions.runtime(.piDurable) as? PiDurableRuntime else { return [] }
    let models = try await pi.models(refresh: request.refresh)
    if request.refresh { await sessions.readAgain(.piDurable) }
    return models
  }
  router.on(SetAPIKey.self) { request, _ in
    let key = request.key?.trimmingCharacters(in: .whitespacesAndNewlines)
    // SessionManager watches both local and synced key changes.
    try await secrets.setAPIKey(request.provider, key?.isEmpty == false ? key : nil)
    return Done()
  }
  router.on(SignOut.self) { request, _ in
    if let runtime = request.runtime {
      try await harnessSignOut(runtime, credential: request.credential)
      await sessions.credentialsChanged(runtime)
      return Done()
    }
    // The Claude subscription is Claude Code's own sign-in: signing out signs Claude Code out.
    if request.provider == PiDurableRuntime.claude { try await harnessSignOut(.claudeCode, credential: nil) }
    try await secrets.setSubscription(request.provider, nil)
    await sessions.credentialsChanged(request.provider == PiDurableRuntime.claude ? .claudeCode : .piDurable)
    return Done()
  }
  router.on(AnswerSignIn.self) { request, _ in
    guard flows.answer(request.flowID, promptID: request.promptID, with: request.answer) else {
      throw ProtocolError(.notFound, "That sign-in is not waiting for an answer.")
    }
    return Done()
  }
  /// The Claude subscription's sign-in: Claude Code's own, the one its harness row runs, so
  /// signing in again switches the account. The Settings row asks for the code the sign-in
  /// page shows; the marker is saved when Claude Code finishes.
  @Sendable func claudeSignIn(_ pi: PiDurableRuntime) throws -> (String, AsyncThrowingStream<SignInEvent, any Error>) {
    let flowID = UUID().uuidString.lowercased()
    let events = try harnessSignIn(StartSignIn(runtime: .claudeCode, signInMethod: "claude-account"), answers: flows.open(flowID))
    let (relayed, continuation) = AsyncThrowingStream<SignInEvent, any Error>.makeStream(bufferingPolicy: .bufferingNewest(64))
    let relay = Task {
      defer { flows.close(flowID) }
      var asked = false
      do {
        for try await event in events {
          switch event {
          case .open:
            continuation.yield(event)
            if !asked {
              asked = true
              continuation.yield(.prompt(id: "code", message: "Paste the code from the Claude sign-in page."))
            }
          case .finished:
            try await secrets.setSubscription(PiDurableRuntime.claude, .object(["type": .string("native")]))
            await sessions.credentialsChanged(.claudeCode)
            let signIn = await pi.signIns()?.first { $0.provider == PiDurableRuntime.claude }
            continuation.yield(.finished(signIn ?? SignIn(provider: PiDurableRuntime.claude, name: "Claude", kind: .subscription, connected: true)))
          default:
            continuation.yield(event)
          }
        }
      } catch {
        if !Task.isCancelled { continuation.yield(.failed(message: "\(error)")) }
      }
      continuation.finish()
    }
    continuation.onTermination = { _ in relay.cancel() }
    return (flowID, relayed)
  }
  router.subscription(StartSignIn.self) { request, caller in
    if let runtime = request.runtime {
      let flowID = UUID().uuidString.lowercased()
      let events = try harnessSignIn(request, answers: flows.open(flowID))
      let (relayed, continuation) = AsyncThrowingStream<SignInEvent, any Error>.makeStream(bufferingPolicy: .bufferingNewest(64))
      let relay = Task {
        defer { flows.close(flowID) }
        do {
          for try await event in events {
            if case .finished = event { await sessions.credentialsChanged(runtime) }
            continuation.yield(event)
          }
        } catch {}
        continuation.finish()
      }
      continuation.onTermination = { _ in relay.cancel() }
      return (flowID, relayed)
    }
    guard let pi = await sessions.runtime(.piDurable) as? PiDurableRuntime else {
      throw ProtocolError(.badRequest, "This machine has no Pi Durable runtime.")
    }
    if request.provider == PiDurableRuntime.claude { return try claudeSignIn(pi) }
    guard PiDurableRuntime.subscriptions.contains(request.provider) else {
      throw ProtocolError(.badRequest, "\(request.provider) does not sign in with a subscription.")
    }
    let flowID = UUID().uuidString.lowercased()
    let answers = flows.open(flowID)
    let (events, continuation) = AsyncThrowingStream<SignInEvent, any Error>.makeStream(bufferingPolicy: .bufferingNewest(64))
    let provider = request.provider
    // A browser sign-in returns to a listener on this machine, which only a browser here can reach.
    // A request on this machine's socket comes from here; one over the tailnet gets the device code.
    let browser = if case .local = caller.origin { true } else { false }
    let task = Task {
      defer { flows.close(flowID) }
      do {
        let login: JSONValue = .object(["action": .string("login"), "provider": .string(provider), "browser": .bool(browser)])
        let result = try await pi.control(login, events: { event in
          if let prompt = event["prompt"], let id = prompt["id"]?.string {
            continuation.yield(.prompt(id: id, message: prompt["message"]?.string ?? ""))
          } else if let url = event["url"]?.string {
            continuation.yield(.open(url: url, code: event["code"]?.string, instructions: event["instructions"]?.string))
          }
        }, answers: answers)
        guard let credential = result["credential"] else { throw RuntimeError.failed("The sign-in returned nothing.") }
        try await secrets.setSubscription(provider, credential)
        await sessions.credentialsChanged(.piDurable)
        let signIn = await pi.signIns()?.first { $0.provider == provider }
          ?? SignIn(provider: provider, name: provider, kind: .subscription, connected: true)
        continuation.yield(.finished(signIn))
      } catch {
        if !Task.isCancelled { continuation.yield(.failed(message: "\(error)")) }
      }
      continuation.finish()
    }
    continuation.onTermination = { _ in task.cancel() }
    return (flowID, events)
  }
}

/// Sign-in flows in progress, each with where its answers go.
private final class SignInFlows: Sendable {
  private let flows = Mutex<[String: AsyncStream<(id: String, answer: String)>.Continuation]>([:])

  func open(_ id: String) -> AsyncStream<(id: String, answer: String)> {
    let (stream, continuation) = AsyncStream<(id: String, answer: String)>.makeStream()
    flows.withLock { $0[id] = continuation }
    return stream
  }

  func answer(_ id: String, promptID: String, with answer: String) -> Bool {
    guard let continuation = flows.withLock({ $0[id] }) else { return false }
    continuation.yield((promptID, answer))
    return true
  }

  func close(_ id: String) {
    flows.withLock { $0.removeValue(forKey: id) }?.finish()
  }
}
