import Foundation
import Testing
import WovenLibrary
import WovenProtocol
@testable import WovenServerKit

/// A stand-in for Pi Durable's control process that lists the three subscriptions.
private let subscriptionsControl = """
import { createInterface } from 'node:readline';
createInterface({ input: process.stdin }).on('line', () => {
  process.stdout.write(JSON.stringify({ result: { providers: [
    { id: 'openai-codex', name: 'ChatGPT', kind: 'subscription' }, { id: 'xai', name: 'Grok', kind: 'subscription' },
    { id: 'claude-subscription', name: 'Claude', kind: 'subscription' }], claudeSignedIn: false, claudeAccount: null, claudeInstalled: false } }) + '\\n');
  process.exit(0);
});
"""

@Test(.enabled(if: Resources.node != nil))
func chatGPTAndGrokSignInAndOutThroughTheirHarnessesAndPiDurableBorrowsTheirTokens() async throws {
  let folder = FileManager.default.temporaryDirectory.appendingPathComponent("woven-sign-in-\(UUID().uuidString)")
  defer { try? FileManager.default.removeItem(at: folder) }
  let harnesses = try StandInHarnesses()
  defer { harnesses.remove() }
  let agent = folder.appendingPathComponent("agent", isDirectory: true)
  try FileManager.default.createDirectory(at: agent.appendingPathComponent("src"), withIntermediateDirectories: true)
  try subscriptionsControl.write(to: agent.appendingPathComponent("src/main.mjs"), atomically: true, encoding: .utf8)

  let socket = "/tmp/wvs-\(UUID().uuidString.prefix(8)).sock"
  var options = WovenServer.Options(dataFolder: folder, socketPath: socket, listen: nil, appVersion: "test",
                                    machineName: "test", tailnet: StandInTailnet(),
                                    runtimes: [PiDurableRuntime(dataFolder: folder, agent: agent)], discoveryInterval: .seconds(3600))
  options.secretStore = FileSecretStore(file: folder.appendingPathComponent("secrets.json"))
  options.harnessCredentials = harnesses.credentials()
  let server = try await WovenServer.start(options)
  defer { server.stopLater() }
  let client = Client(transport: try await connectWebSocket(.unix(path: socket)))
  _ = try await client.open(Hello(role: .ui, machine: Machine(id: "ui", name: "UI"), appVersion: "test"))
  func listed(_ provider: String) async throws -> SignIn? { try await client.call(ListSignIns()).first { $0.provider == provider } }

  let chatGPT = try #require(try await listed("openai-codex"))
  #expect(chatGPT.state == .signedOut && !chatGPT.connected && chatGPT.runtime == .codex)
  #expect(try await listed("claude-subscription")?.state == .notInstalled)

  // Signing in on this machine runs Codex's own browser sign-in, through its app server, its link shown here.
  let token = chatGPTJWT(expires: Date().addingTimeInterval(9 * 24 * 3600))
  try harnesses.set("next-token", token)
  let flow = try await client.subscribe(StartSignIn(provider: "openai-codex"))
  var events: [SignInEvent] = []
  for try await event in flow.events {
    events.append(event)
    if case .finished = event { break }
    if case .failed(let message) = event { Issue.record("The sign-in failed: \(message)"); break }
  }
  guard case .open(let url, let code, _) = events.first else { Issue.record("No link to open."); return }
  #expect(url.hasPrefix("https://auth.example.invalid/oauth/authorize?") && code == nil)
  #expect(events.last == .finished(SignIn(provider: "openai-codex", name: "ChatGPT", kind: .subscription, connected: true,
                                          account: "person@example.com", state: .signedIn, runtime: .codex)))
  #expect(harnesses.calls == ["login chatgpt"])
  #expect(try await listed("openai-codex")?.account == "person@example.com")

  // Pi Durable and channels get the token Codex holds, without a way to renew it; nothing is saved.
  let credentials = await server.secretsForTests.piCredentials()
  #expect(credentials["openai-codex"]?["access"]?.string == token)
  #expect(credentials["openai-codex"]?["refresh"] == nil)
  #expect(try FileSecretStore(file: folder.appendingPathComponent("secrets.json")).read("sign-in/openai-codex") == nil)

  // Remove signs Codex out on this machine.
  _ = try await client.call(SignOut(provider: "openai-codex"))
  #expect(harnesses.calls.last == "logout")
  #expect(try await listed("openai-codex")?.state == .signedOut)
  #expect(await server.secretsForTests.piCredentials()["openai-codex"] == nil)

  // Grok: Grok Build's sign-in, and its sign-out.
  try harnesses.set("auth.json", harnesses.grokFile(testJWT(expires: Date().addingTimeInterval(5 * 3600))))
  let grok = try #require(try await listed("xai"))
  #expect(grok.connected && grok.account == "person@example.com" && grok.runtime == .grokBuild)
  _ = try await client.call(SignOut(provider: "xai"))
  #expect(harnesses.calls.last == "logout")
  #expect(try await listed("xai")?.state == .signedOut)
}

/// A stand-in for Pi Durable's control process whose `providers` reports
/// Claude Code's sign-in as the file `claude` beside it says: true, false or null.
private let claudeControl = """
import { readFileSync } from 'node:fs';
import { createInterface } from 'node:readline';
const lines = createInterface({ input: process.stdin });
lines.on('line', () => {
  const claudeSignedIn = JSON.parse(readFileSync(new URL('./claude', import.meta.url), 'utf8'));
  const claudeAccount = claudeSignedIn ? 'person@example.com' : null;
  process.stdout.write(JSON.stringify({ result: { providers: [{ id: 'claude-subscription', name: 'Claude', kind: 'subscription' }], claudeSignedIn, claudeAccount } }) + '\\n');
  process.exit(0);
});
"""

@Test(.enabled(if: Resources.node != nil))
func claudeSubscriptionFollowsClaudeCodesOwnSignInWithoutAClick() async throws {
  let folder = FileManager.default.temporaryDirectory.appendingPathComponent("woven-claude-sign-in-\(UUID().uuidString)")
  defer { try? FileManager.default.removeItem(at: folder) }
  let agent = folder.appendingPathComponent("agent", isDirectory: true)
  try FileManager.default.createDirectory(at: agent.appendingPathComponent("src"), withIntermediateDirectories: true)
  try claudeControl.write(to: agent.appendingPathComponent("src/main.mjs"), atomically: true, encoding: .utf8)
  let claude = agent.appendingPathComponent("src/claude")

  let socket = "/tmp/wvs-\(UUID().uuidString.prefix(8)).sock"
  var options = WovenServer.Options(dataFolder: folder, socketPath: socket, listen: nil, appVersion: "test", machineName: "test",
                                    tailnet: StandInTailnet(), runtimes: [PiDurableRuntime(dataFolder: folder, agent: agent)],
                                    discoveryInterval: .seconds(3600))
  let secrets = folder.appendingPathComponent("secrets.json")
  options.secretStore = FileSecretStore(file: secrets)
  let server = try await WovenServer.start(options)
  defer { server.stopLater() }
  let client = Client(transport: try await connectWebSocket(.unix(path: socket)))
  _ = try await client.open(Hello(role: .ui, machine: Machine(id: "ui", name: "UI"), appVersion: "test"))

  func listed(_ claudeSignedIn: String) async throws -> Bool? {
    try claudeSignedIn.write(to: claude, atomically: true, encoding: .utf8)
    let signIn = try await client.call(ListSignIns()).first
    // The account shown is the one Claude Code names when it answers.
    #expect(signIn?.account == (claudeSignedIn == "true" ? "person@example.com" : nil))
    return signIn?.connected
  }
  let marker = { try FileSecretStore(file: secrets).read("sign-in/claude-subscription") }

  // Claude Code is signed in: Settings shows it, and its marker is saved for sessions and channels.
  #expect(try await listed("true") == true)
  #expect(try marker() != nil)
  // No answer from Claude Code says nothing: the marker stays.
  #expect(try await listed("null") == true)
  #expect(try marker() != nil)
  // Claude Code signed out: so does Woven.
  #expect(try await listed("false") == false)
  #expect(try marker() == nil)
}
