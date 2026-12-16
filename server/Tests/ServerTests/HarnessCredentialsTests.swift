import Foundation
import Synchronization
import Testing
import WovenLibrary
import WovenProtocol
@testable import WovenServerKit

// The ChatGPT and Grok subscriptions are Codex's and Grok Build's own sign-ins. Stand-in
// `codex` and `grok` scripts play the CLIs, with their sign-ins in files of a test folder;
// nothing reaches a provider or a real harness.

/// A JWT with these claims (unsigned: only its claims are read).
func testJWT(expires: Date, _ claims: [String: JSONValue] = [:]) -> String {
  func part(_ value: JSONValue) -> String {
    (try! Wire.encoder.encode(value)).base64EncodedString()
      .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
  }
  var body = claims
  body["exp"] = .integer(Int64(expires.timeIntervalSince1970))
  return part(.object(["alg": .string("none")])) + "." + part(.object(body)) + ".signature"
}

func chatGPTJWT(expires: Date, email: String = "person@example.com") -> String {
  testJWT(expires: expires, ["https://api.openai.com/profile": .object(["email": .string(email)]),
                             "https://api.openai.com/auth": .object(["chatgpt_account_id": .string("workspace")])])
}

/// A folder with stand-in `codex` and `grok` CLIs. Codex's sign-in is the file `token` (and
/// `mode`, its method); renewing moves `renewed` there, and with `dead` Codex answers a renewal
/// without a token, as it does when its sign-in has ended. `hang` holds `read` or `renew`, which
/// that call then takes too long to answer. Like Codex set up with another model provider, the
/// app server reports no sign-in unless it is started with OpenAI's. Its sign-in
/// (`account/login/start`) gives a link, and a code for the device code sign-in (refused with
/// `refuse`); it then completes with `next-token`, fails as an expired code with `expire`, or
/// with `abandon` waits to be cancelled. Like Codex's, the stand-in `codex login` deletes the
/// sign-in as it starts. Grok Build's sign-in is
/// `auth.json`; renewing moves `renewed.json` there. Each run of interest is written to `calls`.
struct StandInHarnesses {
  let folder: URL
  var auth: URL { folder.appendingPathComponent("auth.json") }

  init() throws {
    folder = FileManager.default.temporaryDirectory.appendingPathComponent("woven-harnesses-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let dir = folder.path
    try write("codex", """
      #!/bin/sh
      dir='\(dir)'
      case "$1" in
      app-server)
        echo "$* BROWSER=$BROWSER" > "$dir/app-server-args"
        openai=no
        case " $* " in *' model_provider=openai '*) openai=yes ;; esac
        while IFS= read -r line; do
          id=$(printf '%s' "$line" | sed -n 's/.*"id":\\([0-9][0-9]*\\).*/\\1/p')
          case "$line" in
          *'"method":"initialize"'*) printf '{"jsonrpc":"2.0","id":%s,"result":{}}\\n' "$id" ;;
          *'"method":"getAuthStatus"'*)
            hang=$(cat "$dir/hang" 2>/dev/null)
            case "$line" in
            *'"refreshToken":true'*)
              echo renew >> "$dir/calls"
              [ "$hang" = renew ] && sleep 5
              sleep 0.3
              if [ -f "$dir/dead" ]; then
                printf '{"jsonrpc":"2.0","id":%s,"result":{"authMethod":"chatgpt","authToken":null,"requiresOpenaiAuth":true}}\\n' "$id"
                continue
              fi
              [ -f "$dir/renewed" ] && mv "$dir/renewed" "$dir/token" ;;
            *) [ "$hang" = read ] && sleep 5 ;;
            esac
            mode=chatgpt
            [ -f "$dir/mode" ] && mode=$(cat "$dir/mode")
            if [ "$openai" = yes ] && [ -f "$dir/token" ]; then
              printf '{"jsonrpc":"2.0","id":%s,"result":{"authMethod":"%s","authToken":"%s","requiresOpenaiAuth":true}}\\n' "$id" "$mode" "$(cat "$dir/token")"
            else
              printf '{"jsonrpc":"2.0","id":%s,"result":{"authMethod":null,"authToken":null,"requiresOpenaiAuth":false}}\\n' "$id"
            fi ;;
          *'"method":"account/login/start"'*)
            case "$line" in
            *'"type":"chatgptDeviceCode"'*)
              echo "login chatgptDeviceCode" >> "$dir/calls"
              if [ -f "$dir/refuse" ]; then
                printf '{"jsonrpc":"2.0","id":%s,"error":{"code":-32603,"message":"device code request failed with status 403 Forbidden"}}\\n' "$id"
                continue
              fi
              printf '{"jsonrpc":"2.0","id":%s,"result":{"type":"chatgptDeviceCode","loginId":"L1","verificationUrl":"https://auth.example.invalid/codex/device","userCode":"ABCD-1234"}}\\n' "$id" ;;
            *)
              echo "login chatgpt" >> "$dir/calls"
              printf '{"jsonrpc":"2.0","id":%s,"result":{"type":"chatgpt","loginId":"L1","authUrl":"https://auth.example.invalid/oauth/authorize?response_type=code"}}\\n' "$id" ;;
            esac
            [ -f "$dir/abandon" ] && continue
            sleep 0.2
            if [ -f "$dir/expire" ]; then
              printf '{"jsonrpc":"2.0","method":"account/login/completed","params":{"loginId":"L1","success":false,"error":"device auth timed out after 15 minutes"}}\\n'
            else
              cp "$dir/next-token" "$dir/token"
              printf '{"jsonrpc":"2.0","method":"account/login/completed","params":{"loginId":"L1","success":true,"error":null}}\\n'
            fi ;;
          *'"method":"account/login/cancel"'*)
            echo cancel >> "$dir/calls"
            printf '{"jsonrpc":"2.0","id":%s,"result":{"status":"canceled"}}\\n' "$id"
            printf '{"jsonrpc":"2.0","method":"account/login/completed","params":{"loginId":"L1","success":false,"error":"Login was not completed"}}\\n' ;;
          esac
        done ;;
      login)
        rm -f "$dir/token"
        echo "cli login $*" >> "$dir/calls"
        sleep 0.2
        cp "$dir/next-token" "$dir/token" ;;
      logout) echo logout >> "$dir/calls"; rm -f "$dir/token" ;;
      esac
      """)
    try write("grok", """
      #!/bin/sh
      dir='\(dir)'
      case "$1" in
      models)
        echo "models $GROK_AUTH_EARLY_INVALIDATION_SECS" >> "$dir/calls"
        sleep 0.3
        [ -f "$dir/renewed.json" ] && mv "$dir/renewed.json" "$dir/auth.json"
        echo 'You are not authenticated.' ;;
      login)
        echo "login $*" >> "$dir/calls"
        echo 'Open https://accounts.example.invalid/device?user_code=WXYZ-9876'
        sleep 0.2
        cp "$dir/next.json" "$dir/auth.json" ;;
      logout) echo logout >> "$dir/calls"; rm -f "$dir/auth.json" ;;
      esac
      """)
  }

  private func write(_ name: String, _ script: String) throws {
    let file = folder.appendingPathComponent(name)
    try script.write(to: file, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path)
  }

  func set(_ name: String, _ text: String?) throws {
    let file = folder.appendingPathComponent(name)
    if let text { try text.write(to: file, atomically: true, encoding: .utf8) } else { try? FileManager.default.removeItem(at: file) }
  }

  func read(_ name: String) -> String? {
    try? String(contentsOf: folder.appendingPathComponent(name), encoding: .utf8)
  }

  func grokFile(_ token: String, email: String = "person@example.com") -> String {
    #"{"https://auth.x.ai::client": {"key": "\#(token)", "refresh_token": "refresh", "email": "\#(email)", "user_id": "user", "team_id": "team", "expires_at": "2026-01-01T00:00:00Z"}}"#
  }

  var calls: [String] {
    (read("calls") ?? "").split(separator: "\n").map(String.init)
  }

  /// Reads the stand-ins' sign-ins; `installed` names the CLIs it finds.
  func credentials(installed: Set<String> = ["codex", "grok"], now: @escaping @Sendable () -> Date = { Date() },
                   patience: Duration = .seconds(15)) -> HarnessCredentials {
    let folder = folder
    return HarnessCredentials(home: folder, scratch: folder.appendingPathComponent("scratch"),
                              environment: ["GROK_AUTH_PATH": auth.path],
                              locate: { installed.contains($0) ? folder.appendingPathComponent($0).path : nil }, now: now,
                              patience: patience)
  }

  func remove() { try? FileManager.default.removeItem(at: folder) }
}

@Test func codexsSignInIsReadAndNamesItsAccount() async throws {
  let harnesses = try StandInHarnesses()
  defer { harnesses.remove() }
  let credentials = harnesses.credentials()
  #expect(await credentials.status(.chatGPT) == .signedOut)
  #expect(await credentials.current(.chatGPT) == nil)

  let token = chatGPTJWT(expires: Date().addingTimeInterval(9 * 24 * 3600))
  try harnesses.set("token", token)
  #expect(await credentials.status(.chatGPT) == .signedIn(account: "person@example.com"))
  let current = try #require(await credentials.current(.chatGPT))
  #expect(current.access == token && current.accountID == "workspace")
  // Pi Durable gets it without a refresh token, so it cannot renew it.
  #expect(current.piCredential["refresh"] == nil && current.piCredential["access"]?.string == token)
  #expect(harnesses.calls.isEmpty)
  // Read with OpenAI's models whatever Codex is set up with, and never able to open a browser.
  #expect(harnesses.read("app-server-args")?.contains("app-server -c model_provider=openai BROWSER=/usr/bin/false") == true)

  // Signed in with an API key: not the subscription, and nothing for Pi Durable.
  try harnesses.set("mode", "apikey")
  #expect(await credentials.status(.chatGPT) == .apiKeyOnly)
  await credentials.forget(.chatGPT)
  #expect(await credentials.current(.chatGPT) == nil)

  // Not installed.
  #expect(await harnesses.credentials(installed: []).status(.chatGPT) == .notInstalled)
}

@Test func aTokenNearingItsEndIsGivenAtOnceWhileCodexRenewsItOnceInTheBackground() async throws {
  let harnesses = try StandInHarnesses()
  defer { harnesses.remove() }
  let token = chatGPTJWT(expires: Date().addingTimeInterval(3600))
  try harnesses.set("token", token)
  let renewed = chatGPTJWT(expires: Date().addingTimeInterval(10 * 24 * 3600))
  try harnesses.set("renewed", renewed)
  let credentials = harnesses.credentials()
  #expect(await credentials.status(.chatGPT) == .signedIn(account: "person@example.com"))
  let tokens = await withTaskGroup(of: String?.self) { group in
    for _ in 0..<8 { group.addTask { await credentials.current(.chatGPT)?.access } }
    return await group.reduce(into: [String?]()) { $0.append($1) }
  }
  // Nobody waited for the renewal: each had the token in hand.
  #expect(tokens.allSatisfy { $0 == token })
  await credentials.settled()
  #expect(harnesses.calls == ["renew"])
  // Kept: asked again, nothing runs.
  #expect(await credentials.current(.chatGPT)?.access == renewed)
  #expect(await credentials.current(.chatGPT)?.access == renewed)
  #expect(harnesses.calls == ["renew"])
}

@Test func withoutATokenEveryoneWaitsForOneRenewal() async throws {
  let harnesses = try StandInHarnesses()
  defer { harnesses.remove() }
  try harnesses.set("token", chatGPTJWT(expires: Date().addingTimeInterval(-60)))
  let renewed = chatGPTJWT(expires: Date().addingTimeInterval(10 * 24 * 3600))
  try harnesses.set("renewed", renewed)
  let credentials = harnesses.credentials()
  let tokens = await withTaskGroup(of: String?.self) { group in
    for _ in 0..<8 { group.addTask { await credentials.current(.chatGPT)?.access } }
    return await group.reduce(into: [String?]()) { $0.append($1) }
  }
  #expect(tokens.allSatisfy { $0 == renewed })
  #expect(harnesses.calls == ["renew"])
}

@Test func aFailedRenewalKeepsTheTokenWhileItLastsTriesAgainAfterAMinuteAndThenAsksForANewSignIn() async throws {
  let harnesses = try StandInHarnesses()
  defer { harnesses.remove() }
  let start = Date()
  let clock = Mutex(start)
  let credentials = harnesses.credentials(now: { clock.withLock { $0 } })
  let token = chatGPTJWT(expires: start.addingTimeInterval(3600))
  try harnesses.set("token", token)
  // No renewed token: Codex could not renew.
  #expect(await credentials.current(.chatGPT)?.access == token)
  await credentials.settled()
  #expect(harnesses.calls == ["renew"])
  #expect(await credentials.status(.chatGPT) == .signedIn(account: "person@example.com"))
  #expect(await credentials.current(.chatGPT)?.access == token)
  await credentials.settled()
  #expect(harnesses.calls == ["renew"])
  clock.withLock { $0 = start.addingTimeInterval(61) }
  #expect(await credentials.current(.chatGPT)?.access == token)
  await credentials.settled()
  #expect(harnesses.calls == ["renew", "renew"])
  // Once it has run out, with Codex still answering with it (as it does when ChatGPT can't be
  // reached): not checked, to try again.
  clock.withLock { $0 = start.addingTimeInterval(3700) }
  #expect(await credentials.current(.chatGPT) == nil)
  guard case .couldNotCheck = await credentials.status(.chatGPT) else { Issue.record("An unreachable ChatGPT ended the sign-in."); return }
  // ChatGPT refused the renewal, so Codex has no token: the sign-in needs doing again, and says why.
  try harnesses.set("dead", "")
  clock.withLock { $0 = start.addingTimeInterval(3800) }
  #expect(await credentials.current(.chatGPT) == nil)
  guard case .needsReconnect(let why) = await credentials.status(.chatGPT) else { Issue.record("Not asking for a new sign-in."); return }
  #expect(why.contains("Sign in again"))
}

@Test func codexThatDoesNotAnswerIsCouldNotCheckNotSignInAgain() async throws {
  let harnesses = try StandInHarnesses()
  defer { harnesses.remove() }
  let start = Date()
  let clock = Mutex(start)
  let credentials = harnesses.credentials(now: { clock.withLock { $0 } }, patience: .milliseconds(500))
  let token = chatGPTJWT(expires: start.addingTimeInterval(9 * 24 * 3600))
  try harnesses.set("token", token)
  try harnesses.set("hang", "read")
  guard case .couldNotCheck = await credentials.status(.chatGPT) else { Issue.record("A silent Codex is not a sign-in that ended."); return }
  #expect(await credentials.current(.chatGPT) == nil)

  // Read once: the token in hand stands while Codex is silent.
  try harnesses.set("hang", nil)
  await credentials.forget(.chatGPT)
  #expect(await credentials.current(.chatGPT)?.access == token)
  try harnesses.set("hang", "read")
  clock.withLock { $0 = start.addingTimeInterval(HarnessCredentials.codexKeptFor + 1) }
  #expect(await credentials.status(.chatGPT) == .signedIn(account: "person@example.com"))

  // A renewal that does not finish leaves the token-less sign-in unchecked, not ended.
  try harnesses.set("hang", "renew")
  try harnesses.set("token", chatGPTJWT(expires: start.addingTimeInterval(-60)))
  await credentials.forget(.chatGPT)
  guard case .couldNotCheck = await credentials.status(.chatGPT) else { Issue.record("An unfinished renewal is not a sign-in that ended."); return }

  // Codex says, asked to renew, that it has no token: that sign-in has ended.
  try harnesses.set("hang", nil)
  try harnesses.set("dead", "")
  await credentials.forget(.chatGPT)
  guard case .needsReconnect = await credentials.status(.chatGPT) else { Issue.record("An ended sign-in is not asking for a new one."); return }
}

@Test func whatWasBegunBeforeAForgetIsNotKeptAfterIt() async throws {
  let harnesses = try StandInHarnesses()
  defer { harnesses.remove() }
  let credentials = harnesses.credentials(patience: .milliseconds(500))
  try harnesses.set("token", chatGPTJWT(expires: Date().addingTimeInterval(-60)))
  try harnesses.set("hang", "renew")
  // A renewal that will fail is under way when the person signs in again.
  let first = Task { await credentials.status(.chatGPT) }
  while !harnesses.calls.contains("renew") { try await Task.sleep(for: .milliseconds(20)) }
  let renewed = chatGPTJWT(expires: Date().addingTimeInterval(10 * 24 * 3600))
  try harnesses.set("hang", nil)
  try harnesses.set("token", renewed)
  await credentials.forget(.chatGPT)
  #expect(await credentials.status(.chatGPT) == .signedIn(account: "person@example.com"))
  guard case .couldNotCheck = await first.value else { Issue.record("The first renewal did not fail."); return }
  // Its failure is not counted against the new sign-in, nor its reading kept.
  #expect(await credentials.renewalFailedRecently(.chatGPT) == false)
  #expect(await credentials.current(.chatGPT)?.access == renewed)
}

@Test func anAPIKeyIsGivenAtOnceWhileCodexHangs() async throws {
  let harnesses = try StandInHarnesses()
  defer { harnesses.remove() }
  let folder = harnesses.folder.appendingPathComponent("server")
  let store = FileSecretStore(file: folder.appendingPathComponent("secrets.json"))
  let library = try await Library.open(folder: folder.appendingPathComponent("library"), machineName: "test")
  let credentials = harnesses.credentials()
  let secrets = try await Secrets.open(library: library, store: store, harness: credentials)
  try await secrets.setAPIKey("anthropic", "test-key")
  let token = chatGPTJWT(expires: Date().addingTimeInterval(9 * 24 * 3600))
  try harnesses.set("token", token)
  try harnesses.set("hang", "read")

  // Nothing in hand and Codex silent: a request for another provider does not wait.
  let clock = ContinuousClock()
  var started = clock.now
  let anthropic = await secrets.piCredentials(for: "anthropic")
  #expect(clock.now - started < .seconds(1))
  #expect(anthropic["anthropic"]?["key"]?.string == "test-key" && anthropic["openai-codex"] == nil)

  // A token in hand is given at once, though Codex is silent.
  try harnesses.set("hang", nil)
  await credentials.forget(.chatGPT)
  _ = await credentials.current(.chatGPT)
  try harnesses.set("hang", "read")
  await credentials.forget(.grok)
  started = clock.now
  let all = await secrets.piCredentials()
  #expect(clock.now - started < .seconds(1))
  #expect(all["openai-codex"]?["access"]?.string == token && all["anthropic"] != nil)
}

@Test func grokBuildsSignInIsReadFromItsFileAndRenewedByGrokBuild() async throws {
  let harnesses = try StandInHarnesses()
  defer { harnesses.remove() }
  let credentials = harnesses.credentials()
  #expect(await credentials.status(.grok) == .signedOut)
  try harnesses.set("auth.json", "not json")
  guard case .couldNotCheck = await credentials.status(.grok) else { Issue.record("A broken file is not a sign-in."); return }
  try harnesses.set("auth.json", "{}")
  #expect(await credentials.status(.grok) == .signedOut)

  let token = testJWT(expires: Date().addingTimeInterval(5 * 3600))
  try harnesses.set("auth.json", harnesses.grokFile(token))
  #expect(await credentials.status(.grok) == .signedIn(account: "person@example.com"))
  #expect(await credentials.current(.grok)?.access == token)
  #expect(harnesses.calls.isEmpty)

  // Near its end: still given, while Grok Build renews it once, however many ask at once.
  await credentials.settled()
  let ending = testJWT(expires: Date().addingTimeInterval(600))
  try harnesses.set("auth.json", harnesses.grokFile(ending))
  let renewed = testJWT(expires: Date().addingTimeInterval(6 * 3600))
  try harnesses.set("renewed.json", harnesses.grokFile(renewed))
  #expect(await credentials.status(.grok) == .signedIn(account: "person@example.com"))
  let tokens = await withTaskGroup(of: String?.self) { group in
    for _ in 0..<8 { group.addTask { await credentials.current(.grok)?.access } }
    return await group.reduce(into: [String?]()) { $0.append($1) }
  }
  #expect(tokens.allSatisfy { $0 == ending || $0 == renewed })
  await credentials.settled()
  #expect(await credentials.current(.grok)?.access == renewed)
  #expect(harnesses.calls.count == 1)
  // Grok Build is told to count the token as ending, but never a whole new token's six hours.
  let early = try #require(harnesses.calls.first.flatMap { Int($0.split(separator: " ").last ?? "") })
  #expect(early > 600 && early < 6 * 3600)

  // Run out and not renewed: Grok Build doesn't say whether it was offline or the sign-in has
  // ended, so it is not checked, to try again or sign in again.
  try harnesses.set("auth.json", harnesses.grokFile(testJWT(expires: Date().addingTimeInterval(-60))))
  await credentials.forget(.grok)
  #expect(await credentials.current(.grok) == nil)
  guard case .couldNotCheck = await credentials.status(.grok) else { Issue.record("An unrenewed sign-in is signed in."); return }
  #expect(await harnesses.credentials(installed: []).status(.grok) == .notInstalled)
}

@Test func chatGPTSignsInWithCodexsBrowserSignInOnThisMachineAndADeviceCodeFromAnother() async throws {
  #expect(try signInMethod(.codex, "chatgpt", local: true) == "chatgpt-browser")
  #expect(try signInMethod(.codex, "chatgpt", local: false) == "chatgpt")
  #expect(try signInMethod(.codex, "openai-api-key", local: true) == "openai-api-key")
  #expect(try signInMethod(.grokBuild, "grok-account", local: true) == "grok-account")
  // The browser sign-in returns to the machine it runs on: never started from another.
  #expect(throws: ProtocolError.self) { try signInMethod(.codex, "chatgpt-browser", local: false) }

  let harnesses = try StandInHarnesses()
  defer { harnesses.remove() }
  try harnesses.set("next-token", chatGPTJWT(expires: Date().addingTimeInterval(9 * 24 * 3600)))
  // Codex's app server runs it: the link, and for the device code sign-in its code.
  let browser = try await signInEvents(harnesses, method: "chatgpt-browser")
  #expect(browser.first == .open(url: "https://auth.example.invalid/oauth/authorize?response_type=code", code: nil, instructions: nil))
  guard case .finished = browser.last else { Issue.record("The sign-in did not finish."); return }
  let device = try await signInEvents(harnesses, method: "chatgpt")
  #expect(device.first == .open(url: "https://auth.example.invalid/codex/device", code: "ABCD-1234", instructions: nil))
  #expect(harnesses.calls == ["login chatgpt", "login chatgptDeviceCode"])

  // A refused device code names ChatGPT's setting for it.
  try harnesses.set("refuse", "")
  #expect(try await signInEvents(harnesses, method: "chatgpt").last == .failed(message:
    "ChatGPT refused the one-time code (status 403). Turn on device code sign-in in ChatGPT's security settings, "
    + "or for a workspace account ask its admin to allow it in the workspace permissions. Then sign in again."))
  #expect(chatGPTDeviceCodeFailure("Error logging in with device code: device code request failed with status 500") == nil)
}

/// The events of a Codex sign-in through the stand-in, to its end.
private func signInEvents(_ harnesses: StandInHarnesses, method: String) async throws -> [SignInEvent] {
  let folder = harnesses.folder
  var events: [SignInEvent] = []
  for try await event in try harnessSignIn(StartSignIn(runtime: .codex, signInMethod: method), answers: AsyncStream { $0.finish() },
                                           locate: { folder.appendingPathComponent($0).path }) {
    events.append(event)
  }
  return events
}

@Test func aChatGPTSignInThatIsAbandonedOrExpiresLeavesCodexsSignInAsItWas() async throws {
  let harnesses = try StandInHarnesses()
  defer { harnesses.remove() }
  let old = chatGPTJWT(expires: Date().addingTimeInterval(9 * 24 * 3600), email: "old@example.com")
  try harnesses.set("token", old)
  try harnesses.set("next-token", chatGPTJWT(expires: Date().addingTimeInterval(9 * 24 * 3600), email: "new@example.com"))
  let credentials = harnesses.credentials()
  let folder = harnesses.folder

  // Abandoned once its link is shown: Codex is told to cancel, and keeps its sign-in.
  try harnesses.set("abandon", "")
  let (opened, open) = AsyncStream<Void>.makeStream()
  let flow = Task {
    for try await event in try harnessSignIn(StartSignIn(runtime: .codex, signInMethod: "chatgpt-browser"),
                                             answers: AsyncStream { $0.finish() }, locate: { folder.appendingPathComponent($0).path }) {
      if case .open = event { open.yield() }
    }
  }
  for await _ in opened { break }
  flow.cancel()
  _ = await flow.result
  for _ in 0..<50 where !harnesses.calls.contains("cancel") { try await Task.sleep(for: .milliseconds(20)) }
  #expect(harnesses.calls == ["login chatgpt", "cancel"])
  #expect(harnesses.read("token") == old)
  #expect(await credentials.status(.chatGPT) == .signedIn(account: "old@example.com"))

  // A device code that expires: the setting is named, and the sign-in is unchanged.
  try harnesses.set("abandon", nil)
  try harnesses.set("expire", "")
  guard case .failed(let why) = try await signInEvents(harnesses, method: "chatgpt").last else {
    Issue.record("An expired code is not a failed sign-in."); return
  }
  #expect(why.hasPrefix("The one-time code expired before ChatGPT confirmed the sign-in."))
  #expect(harnesses.read("token") == old)
  await credentials.forget(.chatGPT)
  #expect(await credentials.status(.chatGPT) == .signedIn(account: "old@example.com"))
}

@Test func theSubscriptionsPiDurableOnceKeptAreRemovedWhenTheServerStarts() async throws {
  let folder = FileManager.default.temporaryDirectory.appendingPathComponent("woven-former-sign-ins-\(UUID().uuidString)")
  defer { try? FileManager.default.removeItem(at: folder) }
  let store = FileSecretStore(file: folder.appendingPathComponent("secrets.json"))
  for name in ["sign-in/openai-codex", "sign-in/xai", "sign-in/claude-subscription"] { try store.write(name, Data(#"{"type":"oauth"}"#.utf8)) }
  let library = try await Library.open(folder: folder.appendingPathComponent("library"), machineName: "test")
  _ = try await Secrets.open(library: library, store: store)
  #expect(try store.read("sign-in/openai-codex") == nil)
  #expect(try store.read("sign-in/xai") == nil)
  // Claude's marker follows Claude Code and stays.
  #expect(try store.read("sign-in/claude-subscription") != nil)
  // Again: nothing to do.
  _ = try await Secrets.open(library: library, store: store)
  #expect(try store.read("machine-key") != nil)
}
