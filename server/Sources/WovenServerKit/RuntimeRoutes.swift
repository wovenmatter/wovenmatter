import Foundation
import Synchronization
import WovenProtocol

/// Requests about the runtimes on this machine and the sign-ins Pi Durable and the bots use.
func registerRuntimes(_ router: inout Router, sessions: SessionManager, secrets: Secrets) {
  registerRuntimeDiscovery(&router, sessions: sessions)
  let flows = SignInFlows()
  let lastStatuses = Mutex<[RuntimeKind: RuntimeStatus]>([:])

  router.on(ListRuntimes.self) { request, _ in
    let runtimes = await sessions.allRuntimes
    return await withTaskGroup(of: RuntimeStatus.self) { group in
      for runtime in runtimes {
        group.addTask {
          // One slow CLI must not hold up the list: it is reported as it last
          // answered, or as not answering when it never has.
          let late = lastStatuses.withLock { $0[runtime.kind] }
            ?? RuntimeStatus(runtime: runtime.kind, name: Harness.named(runtime.kind)?.displayName ?? runtime.kind.rawValue,
                             installed: false, detail: "It did not answer in time.")
          // The registry is asked beside the CLI, under its own limit: a slow or failed
          // registry leaves the status without update information, never without the CLI.
          async let latest = request.checkForUpdates
            ? firstOf(seconds: statusLimit, or: String?.none) { await latestRelease(runtime.kind) } : nil
          var status = await firstOf(seconds: statusLimit, or: late) {
            let status = await runtime.status()
            lastStatuses.withLock { $0[runtime.kind] = status }
            await sessions.observed(status)
            return status
          }
          if request.checkForUpdates { status.latestVersion = await latest }
          return status
        }
      }
      var statuses: [RuntimeStatus] = []
      for await status in group { statuses.append(status) }
      return statuses.sorted { $0.name < $1.name }
    }
  }
  router.on(GetRuntimeConfiguration.self) { request, _ in
    await sessions.offers(request.runtime)
  }
  router.on(InstallRuntime.self) { request, _ in
    guard let runtime = await sessions.runtime(request.runtime) else {
      throw ProtocolError(.badRequest, "This machine has no \(request.runtime.rawValue) runtime.")
    }
    return try await sessions.install(runtime)
  }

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
      try await harnessSignOut(runtime, credential: request.credential, locate: secrets.harness.locate)
      if let provider = HarnessCredentials.Provider(runtime: runtime) { await secrets.harness.forget(provider) }
      await sessions.credentialsChanged(runtime)
      return Done()
    }
    // A subscription is its harness's own sign-in: removing it signs the harness out on this machine.
    if let provider = HarnessCredentials.Provider(rawValue: request.provider) {
      try await harnessSignOut(provider.runtime, credential: nil, locate: secrets.harness.locate)
      await secrets.harness.forget(provider)
      await sessions.credentialsChanged(provider.runtime)
      return Done()
    }
    guard request.provider == PiDurableRuntime.claude else {
      throw ProtocolError(.badRequest, "\(request.provider) does not sign in with a subscription.")
    }
    try await harnessSignOut(.claudeCode, credential: nil, locate: secrets.harness.locate)
    try await secrets.setSubscription(request.provider, nil)
    await sessions.credentialsChanged(.claudeCode)
    return Done()
  }
  router.on(AnswerSignIn.self) { request, _ in
    guard flows.answer(request.flowID, promptID: request.promptID, with: request.answer) else {
      throw ProtocolError(.notFound, "That sign-in is not waiting for an answer.")
    }
    return Done()
  }
  /// A subscription's sign-in: its harness's own (`method`), the one its agent page runs, so
  /// signing in again switches the account. `codePrompt` asks for the code the sign-in page
  /// shows, for a harness that needs it pasted back. `finish` runs when the harness is signed
  /// in and gives the subscription's row as it stands then.
  @Sendable func subscriptionSignIn(runtime: RuntimeKind, method: String, codePrompt: String?,
                                    finish: @escaping @Sendable () async throws -> SignIn)
    throws -> (String, AsyncThrowingStream<SignInEvent, any Error>) {
    let flowID = UUID().uuidString.lowercased()
    let events = try harnessSignIn(StartSignIn(runtime: runtime, signInMethod: method), answers: flows.open(flowID),
                                   locate: secrets.harness.locate)
    let (relayed, continuation) = AsyncThrowingStream<SignInEvent, any Error>.makeStream(bufferingPolicy: .bufferingNewest(64))
    let relay = Task {
      defer { flows.close(flowID) }
      var asked = false
      do {
        for try await event in events {
          switch event {
          case .open:
            continuation.yield(event)
            if let codePrompt, !asked {
              asked = true
              continuation.yield(.prompt(id: "code", message: codePrompt))
            }
          case .finished:
            continuation.yield(.finished(try await finish()))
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
    let local: Bool
    if case .local = caller.origin { local = true } else { local = false }
    if let runtime = request.runtime {
      let flowID = UUID().uuidString.lowercased()
      var request = request
      request.signInMethod = try request.signInMethod.map { try signInMethod(runtime, $0, local: local) }
      let events = try harnessSignIn(request, answers: flows.open(flowID), locate: secrets.harness.locate)
      let (relayed, continuation) = AsyncThrowingStream<SignInEvent, any Error>.makeStream(bufferingPolicy: .bufferingNewest(64))
      let relay = Task {
        defer { flows.close(flowID) }
        do {
          for try await event in events {
            if case .finished = event {
              if let provider = HarnessCredentials.Provider(runtime: runtime) { await secrets.harness.forget(provider) }
              await sessions.credentialsChanged(runtime)
            }
            continuation.yield(event)
          }
        } catch {}
        continuation.finish()
      }
      continuation.onTermination = { _ in relay.cancel() }
      return (flowID, relayed)
    }
    // ChatGPT and Grok: Codex's and Grok Build's own sign-ins.
    if let provider = HarnessCredentials.Provider(rawValue: request.provider) {
      let method = try signInMethod(provider.runtime, provider.signInMethod, local: local)
      return try subscriptionSignIn(runtime: provider.runtime, method: method, codePrompt: nil) {
        await secrets.harness.forget(provider)
        await sessions.credentialsChanged(provider.runtime)
        return PiDurableRuntime.signIn(provider, name: provider.name, status: await secrets.harness.status(provider))
      }
    }
    guard request.provider == PiDurableRuntime.claude else {
      throw ProtocolError(.badRequest, "\(request.provider) does not sign in with a subscription.")
    }
    // Claude: Claude Code's own sign-in, whose page shows a code to paste back. The marker
    // is saved when Claude Code finishes.
    let pi = await sessions.runtime(.piDurable) as? PiDurableRuntime
    return try subscriptionSignIn(runtime: .claudeCode, method: "claude-account",
                                  codePrompt: "Paste the code from the Claude sign-in page.") {
      try await secrets.setSubscription(PiDurableRuntime.claude, .object(["type": .string("native")]))
      await sessions.credentialsChanged(.claudeCode)
      return await pi?.signIns()?.first { $0.provider == PiDurableRuntime.claude }
        ?? SignIn(provider: PiDurableRuntime.claude, name: "Claude", kind: .subscription, connected: true, state: .signedIn,
                  runtime: .claudeCode)
    }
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

/// The sign-in to run for a harness's `method`. Codex's ChatGPT sign-in asked
/// for on this machine's own socket is its browser sign-in: the sign-in page
/// returns to Codex's listener here, and needs no device code, which ChatGPT
/// accounts may have turned off. Over the tailnet the browser is on another
/// machine, so it stays the device code sign-in.
func signInMethod(_ runtime: RuntimeKind, _ method: String, local: Bool) throws -> String {
  guard runtime == .codex else { return method }
  if method == "chatgpt-browser" && !local {
    throw ProtocolError(.badRequest, "ChatGPT's browser sign-in returns to the machine it runs on, so it starts only from "
      + "Woven Matter on that machine. From here, sign in with a one-time code.")
  }
  return method == HarnessCredentials.Provider.chatGPT.signInMethod && local ? "chatgpt-browser" : method
}

/// How long one runtime's status may take in a list.
private let statusLimit = 20.0

/// The value `body` returns, or `fallback` when it takes longer than `seconds`.
/// `body` is cancelled then, and not waited for.
func firstOf<T: Sendable>(seconds: Double, or fallback: T, _ body: @escaping @Sendable () async -> T) async -> T {
  let (results, deliver) = AsyncStream<T>.makeStream()
  let work = Task { deliver.yield(await body()) }
  let timer = Task {
    try await Task.sleep(for: .seconds(seconds))
    deliver.yield(fallback)
  }
  var result = fallback
  for await value in results {
    result = value
    break
  }
  work.cancel()
  timer.cancel()
  return result
}
