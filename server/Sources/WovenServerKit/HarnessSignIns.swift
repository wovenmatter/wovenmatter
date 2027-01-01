import Foundation
import Synchronization
import WovenProtocol

// Harness CLIs' own sign-ins on this machine: the catalog's sign-in and
// sign-out commands, run by this server, with the link and code they print
// passed on to the UI. The CLIs keep their sign-ins themselves.

/// Runs `command` with `/bin/sh`, the CLI's own folder first on the path, so the
/// catalog's bare command names are the CLI this server found.
func harnessShell(_ command: String, cli: String, input: URL? = nil,
                  timeout: Duration = .seconds(60)) async -> (status: Int32, output: String, errors: String) {
  await ChildProcess.run("/bin/sh", ["-c", command], environment: harnessEnvironment(cli: cli), input: input, leads: true,
                         timeout: timeout)
}

private func harnessEnvironment(cli: String) -> [String: String] {
  let folder = URL(fileURLWithPath: cli).deletingLastPathComponent().path
  let path = ChildProcess.searchPath(ProcessInfo.processInfo.environment["PATH"])
  // The UI shows the link; the CLI never opens a browser on the server's machine.
  return ["PATH": "\(folder):\(path)", "BROWSER": "/usr/bin/false", "NO_OPEN_BROWSER": "1"]
}

/// The account a status command names, when it names one: Claude Code's JSON,
/// and how Codex says it is signed in. Grok Build's account is the one its
/// sign-in file names (`grokAuth`), when the server reads one.
func reportedAccounts(_ kind: RuntimeKind, _ output: String, grokAuth: URL?) -> [RuntimeAccount] {
  if kind == .codex {
    if output.range(of: "using ChatGPT", options: .caseInsensitive) != nil { return [RuntimeAccount(method: "ChatGPT subscription", name: nil)] }
    if output.range(of: "API key", options: .caseInsensitive) != nil { return [RuntimeAccount(method: "API key", name: nil)] }
    return []
  }
  if kind == .grokBuild {
    guard let grokAuth, case .found(let token?) = HarnessCredentials.grokToken(at: grokAuth) else { return [] }
    return [RuntimeAccount(method: "Grok subscription", name: token.account)]
  }
  guard kind == .claudeCode, let data = output.data(using: .utf8),
        let json = try? JSONDecoder().decode([String: JSONValue].self, from: data) else { return [] }
  let name = json["email"]?.string ?? json["apiKeyName"]?.string
  switch json["authMethod"]?.string {
  case "claude.ai": return [RuntimeAccount(method: "Claude subscription", name: name)]
  case "api_key", "apiKey", "api-key": return [RuntimeAccount(method: "API key", name: name)]
  default: return []
  }
}

/// A harness's sign-in on this machine, for `StartSignIn` with a runtime.
/// Events carry the link and code the command prints; answers (a code from
/// the sign-in page) go to its standard input. `locate` finds the CLI.
func harnessSignIn(_ request: StartSignIn, answers: AsyncStream<(id: String, answer: String)>,
                   locate: (String) -> String? = { ChildProcess.find($0) })
  throws -> AsyncThrowingStream<SignInEvent, any Error> {
  guard let runtime = request.runtime, let harness = Harness.named(runtime),
        let method = harness.authentication?.methods?.first(where: { $0.id == request.signInMethod }) else {
    throw ProtocolError(.badRequest, "\(request.runtime?.rawValue ?? request.provider) has no such sign-in.")
  }
  guard let use = CLIUpdates.shared.useNow(harness.cliCommand ?? harness.command) else {
    throw ProtocolError(.busy, "\(harness.displayName) is being installed or updated on this machine. Sign in once that is done.")
  }
  guard let cli = (harness.cliCommand ?? harness.command).nilIfEmpty.flatMap(locate) else {
    throw ProtocolError(.failed, "\(harness.displayName) is not installed on this machine.")
  }
  var environment = harnessEnvironment(cli: cli)
  if let login = method.appServerLogin {
    return codexAppServerSignIn(login, cli: cli, environment: environment, name: harness.displayName, runtime: runtime, use: use,
                                deviceCode: method.id == HarnessCredentials.Provider.chatGPT.signInMethod)
  }
  var command = method.command
  if method.inputSecret == true {
    guard let key = request.key?.trimmingCharacters(in: .whitespacesAndNewlines), !key.isEmpty else {
      throw ProtocolError(.badRequest, "This sign-in needs a key.")
    }
    // The key reaches the command on its standard input, never its arguments.
    environment["WOVEN_SIGN_IN_KEY"] = key
    command = #"printf '%s\n' "$WOVEN_SIGN_IN_KEY" | "# + command
  }
  let marker = "woven-sign-in-exit"
  let process = try ChildProcess(executable: "/bin/sh", arguments: ["-c", "\(command) 2>&1; woven_status=$?; echo; echo \"\(marker) $woven_status\""],
                                 directory: FileManager.default.homeDirectoryForCurrentUser.path, environment: environment, use: use)
  let (events, continuation) = AsyncThrowingStream<SignInEvent, any Error>.makeStream(bufferingPolicy: .bufferingNewest(64))
  let name = harness.displayName
  let reader = Task {
    var output = ""
    var shown: SignInLink?
    var status: Int32?
    for await line in process.lines {
      if line.hasPrefix(marker + " ") {
        status = Int32(line.dropFirst(marker.count + 1).trimmingCharacters(in: .whitespaces))
        continue
      }
      output = String((output + line + "\n").suffix(8000))
      if let link = SignInLink(output), link != shown {
        shown = link
        continuation.yield(.open(url: link.url, code: link.code, instructions: nil))
      }
    }
    if status == 0 {
      continuation.yield(.finished(SignIn(provider: runtime.rawValue, name: name, kind: .subscription, connected: true)))
    } else if !Task.isCancelled {
      let tail = SignInLink.sanitized(output).trimmingCharacters(in: .whitespacesAndNewlines).suffix(1500)
      let refused = runtime == .codex && method.id == HarnessCredentials.Provider.chatGPT.signInMethod
        ? chatGPTDeviceCodeFailure(String(tail)) : nil
      continuation.yield(.failed(message: refused ?? (tail.isEmpty ? "\(name)'s sign-in did not finish." : String(tail))))
    }
    continuation.finish()
  }
  let answering = Task {
    for await answer in answers { process.send(answer.answer.trimmingCharacters(in: .whitespacesAndNewlines)) }
  }
  continuation.onTermination = { _ in
    reader.cancel()
    answering.cancel()
    Task { await process.stop() }
  }
  return events
}

/// Codex's ChatGPT sign-in, run by its app server (`account/login/start` of
/// type `login`): unlike `codex login`, which deletes Codex's sign-in as it
/// starts, it keeps the one Codex has until the new one succeeds, so a sign-in
/// that is cancelled, fails or expires changes nothing. Its link (and the
/// one-time code of `chatgptDeviceCode`) are passed on; the app server stays up
/// until Codex says the sign-in completed, and is told to cancel it when the
/// sign-in is abandoned. Codex applies its own settings, such as a forced
/// sign-in method or where it keeps the sign-in.
func codexAppServerSignIn(_ login: String, cli: String, environment: [String: String], name: String, runtime: RuntimeKind,
                          use: CLIUpdates.Use? = nil,
                          deviceCode: Bool, patience: Duration = .seconds(60), limit: Duration = .seconds(20 * 60))
  -> AsyncThrowingStream<SignInEvent, any Error> {
  let (events, continuation) = AsyncThrowingStream<SignInEvent, any Error>.makeStream(bufferingPolicy: .bufferingNewest(64))
  let (completions, completed) = AsyncStream<(id: String?, success: Bool, error: String?)>.makeStream()
  let loginID = Mutex<String?>(nil)
  let work = Task {
    let child: ChildProcess
    do {
      child = try ChildProcess(executable: cli, arguments: ["app-server", "-c", "model_provider=openai"],
                               directory: FileManager.default.homeDirectoryForCurrentUser.path, environment: environment, use: use)
    } catch {
      continuation.yield(.failed(message: "\(name) could not start its sign-in: \(error)"))
      continuation.finish()
      return
    }
    let connection = ACPConnection(child: child)
    await connection.start(receive: { incoming in
      switch incoming {
      case .notification(let method, let params) where method == "account/login/completed":
        completed.yield((params["loginId"]?.string, params["success"]?.bool == true, params["error"]?.string))
      case .request(let id, _, _):
        await connection.respond(id, error: "Woven Matter only signs in here.", code: -32601)
      default: break
      }
    }, ended: { completed.finish() })
    func failed(_ message: String) -> SignInEvent {
      .failed(message: (deviceCode ? chatGPTDeviceCodeFailure(message) : nil) ?? message)
    }
    do {
      _ = try await connection.request("initialize", .object(["clientInfo": .object([
        "name": .string(ACPProfile.clientName), "version": .string("1")])]), timeout: patience)
      await connection.notify("initialized", .object([:]))
      let started = try await connection.request("account/login/start", .object(["type": .string(login)]), timeout: patience)
      let id = started["loginId"]?.string
      loginID.withLock { $0 = id }
      guard let url = (started["authUrl"] ?? started["verificationUrl"])?.string else {
        throw RuntimeError.failed("\(name) did not give a sign-in link.")
      }
      continuation.yield(.open(url: url, code: started["userCode"]?.string, instructions: nil))
      let timer = Task {
        try await Task.sleep(for: limit)
        completed.yield((id, false, "The sign-in was not completed in time."))
      }
      var outcome: SignInEvent = failed("\(name)'s sign-in did not finish.")
      for await completion in completions where completion.id == nil || completion.id == id {
        outcome = completion.success
          ? .finished(SignIn(provider: runtime.rawValue, name: name, kind: .subscription, connected: true))
          : failed(completion.error ?? "\(name)'s sign-in did not finish.")
        break
      }
      timer.cancel()
      if case .finished = outcome { loginID.withLock { $0 = nil } }
      if !Task.isCancelled { continuation.yield(outcome) }
    } catch {
      if !Task.isCancelled { continuation.yield(failed("\(error)")) }
    }
    // A sign-in that did not succeed is cancelled; Codex's sign-in stays as it was.
    if let id = loginID.withLock({ $0 }) {
      _ = try? await connection.request("account/login/cancel", .object(["loginId": .string(id)]), timeout: .seconds(5))
    }
    await connection.stop()
    continuation.finish()
  }
  continuation.onTermination = { _ in
    work.cancel()
    // Wakes the wait, which then cancels the sign-in and stops the app server.
    completed.yield((loginID.withLock { $0 }, false, nil))
  }
  return events
}

/// ChatGPT turns its device code sign-in on per account (security settings) or
/// per workspace (an admin's permissions), and Codex doesn't say which refused
/// it. So a clear refusal (not enabled, or a 401 or 403) and a code that
/// expires name that setting; nil for any other failure, which keeps Codex's own words.
func chatGPTDeviceCodeFailure(_ output: String) -> String? {
  let setting = "Turn on device code sign-in in ChatGPT's security settings, or for a workspace account ask its admin to allow it "
    + "in the workspace permissions. Then sign in again."
  func has(_ pattern: String) -> Bool { output.range(of: pattern, options: [.regularExpression, .caseInsensitive]) != nil }
  let status = output.range(of: #"status \d{3}"#, options: .regularExpression).map { String(output[$0].suffix(3)) }
  if has("device code login is not enabled")
    || (has("device (code request|auth) failed") && (status == "401" || status == "403" || has("denied|disabled|not[ _]enabled"))) {
    return "ChatGPT refused the one-time code\(status.map { " (status \($0))" } ?? ""). \(setting)"
  }
  if has("device (code has expired|auth timed out)") {
    return "The one-time code expired before ChatGPT confirmed the sign-in. If ChatGPT wouldn't accept it, "
      + "device code sign-in may be off. \(setting)"
  }
  return nil
}

/// Signs a harness out on this machine with the catalog's command; for
/// OpenCode, removes one saved account (`credential` is "integration credential").
func harnessSignOut(_ runtime: RuntimeKind, credential: String?,
                    locate: (String) -> String? = { ChildProcess.find($0) }) async throws {
  guard let harness = Harness.named(runtime) else { throw ProtocolError(.failed, "\(runtime.rawValue) is not installed on this machine.") }
  let use = try await CLIUpdates.shared.use(harness.cliCommand ?? harness.command)
  defer { use.end() }
  guard let cli = (harness.cliCommand ?? harness.command).nilIfEmpty.flatMap(locate) else {
    throw ProtocolError(.failed, "\(runtime.rawValue) is not installed on this machine.")
  }
  let result: (status: Int32, output: String, errors: String)
  if runtime == .openCode {
    let parts = (credential ?? "").split(separator: " ").map(String.init)
    guard parts.count == 2 else { throw ProtocolError(.badRequest, "Name the OpenCode account to remove.") }
    result = await ChildProcess.run(cli, ["auth", "logout", "--standalone", parts[0], parts[1]],
                                    environment: harnessEnvironment(cli: cli), timeout: .seconds(30))
  } else {
    guard let command = harness.authentication?.signOutCommand else {
      throw ProtocolError(.badRequest, "\(harness.displayName) has no sign-out.")
    }
    result = await harnessShell(command, cli: cli, timeout: .seconds(30))
  }
  guard result.status == 0 else {
    throw ProtocolError(.failed, "\(harness.displayName) could not sign out: \(result.output.suffix(1000))")
  }
}

/// The first HTTPS link and the one-time code in a sign-in command's output.
struct SignInLink: Equatable {
  var url: String
  var code: String?

  init?(_ output: String) {
    let text = Self.sanitized(output)
    let urls = Self.matches(#"https?://[^\s<>"']+"#, in: text)
      .map { $0.replacingOccurrences(of: #"[),.;]+$"#, with: "", options: .regularExpression) }
      .compactMap { URL(string: $0) }
      .filter { $0.scheme == "https" && $0.host != nil }
    guard let first = urls.first else { return nil }
    let urlCode = urls.lazy.compactMap { url in
      URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?
        .first { $0.name == "user_code" }?.value.flatMap { $0.isEmpty ? nil : $0 }
    }.first
    url = first.absoluteString
    code = urlCode ?? Self.promptedCode(text) ?? Self.labeledCode(text)
  }

  /// Output without terminal escapes or control characters.
  static func sanitized(_ output: String) -> String {
    output
      .replacingOccurrences(of: "\u{1b}\\[[0-?]*[ -/]*[@-~]", with: "", options: .regularExpression)
      .unicodeScalars.filter { $0 == "\n" || $0 == "\t" || (0x20...0x7E).contains($0.value) }
      .reduce(into: "") { $0.unicodeScalars.append($1) }
  }

  private static func labeledCode(_ text: String) -> String? {
    let pattern = #"(?:one[- ]time|device|authorization|confirm\s+this)?\s*code(?:\s+in\s+your\s+browser)?(?:\s+is)?\s*[:\-]?\s*([A-Z0-9]{4,}(?:-[A-Z0-9]{3,})*)"#
    guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]),
          let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
          let range = Range(match.range(at: 1), in: text) else { return nil }
    return normalizedCode(String(text[range]))
  }

  private static func promptedCode(_ text: String) -> String? {
    let lines = text.components(separatedBy: .newlines)
    let label = #"\b(?:(?:one[- ]time|device|authorization|confirmation)\s+)?code\b"#
    for (index, line) in lines.enumerated()
    where line.range(of: label, options: [.regularExpression, .caseInsensitive]) != nil {
      for offset in 1...3 where index + offset < lines.count {
        if let code = normalizedCode(lines[index + offset]) { return code }
      }
    }
    return nil
  }

  private static func normalizedCode(_ value: String) -> String? {
    let candidate = value.trimmingCharacters(in: .whitespaces)
    guard candidate.range(of: #"^[A-Z0-9]{4,}(?:-[A-Z0-9]{3,})*$"#, options: .regularExpression) != nil,
          !["AUTHORIZATION", "CONFIRMATION", "CONTINUE", "BROWSER", "DEVICE", "LOGIN", "OPENAI", "CHATGPT"].contains(candidate)
    else { return nil }
    return candidate
  }

  private static func matches(_ pattern: String, in text: String) -> [String] {
    guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }
    return regex.matches(in: text, range: NSRange(text.startIndex..., in: text)).compactMap {
      Range($0.range, in: text).map { String(text[$0]) }
    }
  }
}

private extension String {
  var nilIfEmpty: String? { isEmpty ? nil : self }
}
