import Foundation
import Testing
import WovenLibrary
import WovenProtocol
@testable import WovenServerKit

/// A stand-in for Pi Durable's control process whose server check reports the
/// file `catalog` beside it: its models and their token limits.
private let probeControl = """
import { readFileSync } from 'node:fs';
import { createInterface } from 'node:readline';
const lines = createInterface({ input: process.stdin });
lines.on('line', line => {
  const request = JSON.parse(line);
  const catalog = JSON.parse(readFileSync(new URL('./catalog', import.meta.url), 'utf8'));
  process.stdout.write(JSON.stringify({ result: { url: request.url, ...catalog } }) + '\\n');
  process.exit(0);
});
"""

@Test(.enabled(if: Resources.node != nil))
func modelServerLimitsComeFromItsCatalogOrThePersonAndReachPiDurable() async throws {
  let folder = FileManager.default.temporaryDirectory.appendingPathComponent("woven-model-servers-\(UUID().uuidString)")
  defer { try? FileManager.default.removeItem(at: folder) }
  let agent = folder.appendingPathComponent("agent", isDirectory: true)
  try FileManager.default.createDirectory(at: agent.appendingPathComponent("src"), withIntermediateDirectories: true)
  try probeControl.write(to: agent.appendingPathComponent("src/main.mjs"), atomically: true, encoding: .utf8)
  let catalog = agent.appendingPathComponent("src/catalog")

  // A server saved before context windows were kept: its models, URL, key and check time only.
  let store = FileSecretStore(file: folder.appendingPathComponent("secrets.json"))
  let earlier = "local-server-0190a000-0000-7000-8000-000000000002"
  try store.write("local-model-servers", Data("""
  [{"server":{"id":"\(earlier)","url":"http://127.0.0.1:9/v1","models":["old"],"verifiedAt":0},"key":"old-key"}]
  """.utf8))

  let socket = "/tmp/wvm-\(UUID().uuidString.prefix(8)).sock"
  var options = WovenServer.Options(dataFolder: folder, socketPath: socket, listen: nil, appVersion: "test", machineName: "test",
                                    tailnet: StandInTailnet(), runtimes: [PiDurableRuntime(dataFolder: folder, agent: agent)],
                                    discoveryInterval: .seconds(3600))
  options.secretStore = store
  let server = try await WovenServer.start(options)
  defer { server.stopLater() }
  let client = Client(transport: try await connectWebSocket(.unix(path: socket)))
  _ = try await client.open(Hello(role: .ui, machine: Machine(id: "ui", name: "UI"), appVersion: "test"))

  // The earlier server still lists, with no context window known.
  let listed = try await client.call(ListLocalModelServers())
  #expect(listed.map(\.id) == [earlier])
  #expect(listed.first?.limit(.contextWindow, of: "old").tokens == nil)
  #expect(listed.first?.limit(.maxOutputTokens, of: "old").tokens == nil)
  #expect(listed.first?.displayName(of: "old") == "old")

  // One model reports 65,536 tokens and its name; the other, like OpenAI's catalog, only its id.
  try #"{"models":["qwen-64k","bare"],"contextWindows":{"qwen-64k":65536,"bare":0},"maxOutputTokens":{"qwen-64k":24576,"bare":1.5,"unlisted":5},"names":{"qwen-64k":" Qwen 64K ","bare":"bare"}}"#
    .write(to: catalog, atomically: true, encoding: .utf8)
  var connected = try await client.call(ConnectLocalModelServer(url: "http://127.0.0.1:8/v1", key: "key"))
  #expect(connected.reportedContextWindows == ["qwen-64k": 65536])
  #expect(connected.reportedMaxOutputTokens == ["qwen-64k": 24576])
  #expect(connected.limit(.maxOutputTokens, of: "qwen-64k").tokens == 24576)
  #expect(connected.reportedNames == ["qwen-64k": "Qwen 64K"])
  #expect(connected.displayName(of: "qwen-64k") == "Qwen 64K")
  #expect(connected.displayName(of: "bare") == "bare")
  #expect(connected.limit(.contextWindow, of: "qwen-64k").tokens == 65536)
  #expect(connected.limit(.contextWindow, of: "bare").tokens == nil)

  // The person gives the id-only model its window; a count that is not one, or a model not listed, is refused.
  connected = try await client.call(SetLocalModelLimit(id: connected.id, model: "bare", limit: .contextWindow, tokens: 32768))
  #expect(connected.limit(.contextWindow, of: "bare").tokens == 32768)
  await #expect(throws: (any Error).self) { try await client.call(SetLocalModelLimit(id: connected.id, model: "bare", limit: .contextWindow, tokens: 0)) }
  await #expect(throws: (any Error).self) { try await client.call(SetLocalModelLimit(id: connected.id, model: "gone", limit: .contextWindow, tokens: 4096)) }

  connected = try await client.call(SetLocalModelLimit(id: connected.id, model: "bare", limit: .maxOutputTokens, tokens: 8192))
  await #expect(throws: (any Error).self) {
    try await client.call(SetLocalModelLimit(id: connected.id, model: "bare", limit: .maxOutputTokens, tokens: -1))
  }

  // Checking again takes the catalog afresh, names included, and keeps what the person set. This time the server reports
  // reasoning: kept as reported, without names that are not efforts, a default it does not list, or a model it
  // does not list.
  try #"""
  {"models":["qwen-64k","bare"],"contextWindows":{"qwen-64k":131072},"maxOutputTokens":{"bare":12288},"names":{"bare":"Bare Model"},"reasoning":{
    "qwen-64k":{"efforts":["none","low","high","xhigh","has space"],"defaultEffort":"high","defaultEnabled":true,"mandatory":false},
    "bare":{"efforts":[],"defaultEffort":"high"},"gone":{"efforts":["low"]}}}
  """#.write(to: catalog, atomically: true, encoding: .utf8)
  connected = try await client.call(ConnectLocalModelServer(url: "", key: "", replacing: connected.id))
  #expect(connected.reportedContextWindows == ["qwen-64k": 131072])
  #expect(connected.contextWindows == ["bare": 32768])
  #expect(connected.reportedMaxOutputTokens == ["bare": 12288])
  #expect(connected.limit(.maxOutputTokens, of: "bare").override == 8192)
  #expect(connected.limit(.maxOutputTokens, of: "qwen-64k").tokens == nil)
  #expect(connected.reportedNames == ["bare": "Bare Model"])
  #expect(connected.reportedReasoning == ["qwen-64k": LocalModelReasoning(efforts: ["none", "low", "high", "xhigh"], defaultEffort: "high",
                                                                          defaultEnabled: true, mandatory: false)])
  #expect(try await client.call(ListLocalModelServers()).first { $0.id == connected.id }?.reportedReasoning == connected.reportedReasoning)

  // Pi Durable is given each model's name and limits as Settings shows them. Unknown values stay absent.
  let pi = await server.secretsForTests.piLocalServers().array ?? []
  #expect(pi.first { $0["id"]?.string == earlier }?["contextWindows"] == .object([:]))
  #expect(pi.first { $0["id"]?.string == earlier }?["maxOutputTokens"] == .object([:]))
  #expect(pi.first { $0["id"]?.string == connected.id }?["maxOutputTokens"] == .object(["bare": .integer(8192)]))
  #expect(pi.first { $0["id"]?.string == connected.id }?["contextWindows"] == .object(["qwen-64k": .integer(131072), "bare": .integer(32768)]))
  #expect(pi.first { $0["id"]?.string == connected.id }?["names"] == .object(["qwen-64k": .string("qwen 64k"), "bare": .string("Bare Model")]))
  // And the reasoning each model reported; a server saved before reasoning was kept gives none.
  #expect(pi.first { $0["id"]?.string == earlier }?["reasoning"] == .object([:]))
  #expect(pi.first { $0["id"]?.string == connected.id }?["reasoning"] == .object(["qwen-64k": .object([
    "efforts": .array(["none", "low", "high", "xhigh"].map(JSONValue.string)), "defaultEffort": .string("high"),
    "defaultEnabled": .bool(true), "mandatory": .bool(false)])]))

  connected = try await client.call(SetLocalModelLimit(id: connected.id, model: "bare", limit: .maxOutputTokens, tokens: nil))
  #expect(connected.maxOutputTokens == nil)
  #expect(connected.limit(.maxOutputTokens, of: "bare").tokens == 12288)
  #expect(connected.limit(.contextWindow, of: "bare").tokens == 32768)

  // Clearing the window the person set leaves the model without one again.
  connected = try await client.call(SetLocalModelLimit(id: connected.id, model: "bare", limit: .contextWindow, tokens: nil))
  #expect(connected.contextWindows == nil)
  #expect(connected.limit(.contextWindow, of: "bare").tokens == nil)
}

@Test func savedLimitsResolveIndependentlyAndIgnoreInvalidCounts() throws {
  // Existing servers can have both kinds of context value but no output metadata.
  var server = try JSONDecoder().decode(LocalModelServer.self, from: Data(#"""
  {"id":"local-server-x","url":"http://127.0.0.1:1/v1","models":["m"],"verifiedAt":0,
   "reportedContextWindows":{"m":65536},"contextWindows":{"m":32768}}
  """#.utf8))
  #expect(server.limit(.contextWindow, of: "m").tokens == 32768)
  #expect(server.limit(.maxOutputTokens, of: "m").tokens == nil)
  server.contextWindows = ["m": 0]
  server.reportedMaxOutputTokens = ["m": -1]
  server.maxOutputTokens = ["m": 2147483648]
  #expect(server.limit(.contextWindow, of: "m").tokens == 65536)
  #expect(server.limit(.maxOutputTokens, of: "m").tokens == nil)
}

@Test func modelServerModelsReadAsNamesWhenTheirServerGivesOnlyIds() {
  let cases = [
    "hf:magnitudedev/Qwen4-35B-A3B-GGUF/NVFP4/Qwen4-35B-A3B-NVFP4-00001-of-00002.gguf": "Qwen4 35B A3B",
    "hf:unsloth/gemma-4-12b-it-GGUF:Q8_0": "gemma 4 12b it Q8_0",
    "Qwen/Qwen3-32B": "Qwen3 32B",
    "mlx-community/Qwen3-4B-MLX-4bit": "Qwen3 4B 4bit",
    "qwen3:32b": "qwen3 32b",
    "/models/llama-3.1-8b-instruct.Q4_K_M.gguf": "llama 3.1 8b instruct.Q4_K_M",
    "gpt-oss-20b": "gpt oss 20b",
    "hf:": "hf:",
  ]
  for (id, name) in cases { #expect(LocalModelServer.readableName(id) == name, "\(id)") }

  // A reported name comes first; the id is never changed.
  let server = LocalModelServer(id: "local-server-x", url: "http://127.0.0.1:1/v1", models: ["hf:a/B-GGUF", "c"], verifiedAt: Date(),
                                reportedNames: ["hf:a/B-GGUF": "Model B"])
  #expect(server.displayName(of: "hf:a/B-GGUF") == "Model B")
  #expect(server.displayName(of: "c") == "c")
  #expect(server.models == ["hf:a/B-GGUF", "c"])

  // A reported name's trailing note, such as Magnitude's quantization, is left out unless two models would then share a name.
  let magnitude = LocalModelServer(id: "local-server-y", url: "http://127.0.0.1:1/v1", models: ["flash", "q4", "a", "b"], verifiedAt: Date(),
                                   reportedNames: ["flash": "Qwen3.8 Flash Next (Q2)", "q4": "Qwen4 35B-A3B (NVFP4)",
                                                   "a": "Gemma 4 (Q4)", "b": "Gemma 4 (Q8)"])
  #expect(magnitude.displayName(of: "flash") == "Qwen3.8 Flash Next")
  #expect(magnitude.displayName(of: "q4") == "Qwen4 35B-A3B")
  #expect(magnitude.displayName(of: "a") == "Gemma 4 (Q4)")
  #expect(magnitude.displayName(of: "b") == "Gemma 4 (Q8)")
}

@Test func onlyOneLineNamesThatAreNotTheIdCountAsReportedNames() {
  let names = reportedNames(.object(["a": .string("Model A"), "b": .string("b"), "c": .string("  "), "d": .string("two\nlines"),
                                     "e": .string(String(repeating: "x", count: 257)), "f": .integer(3), "unlisted": .string("Other")]),
                            models: ["a", "b", "c", "d", "e", "f"])
  #expect(names == ["a": "Model A"])
}

/// A stand-in for Pi Durable that answers its control process and speaks ACP. It offers every model of the
/// model servers its settings name, with each model's reported efforts as its thinking levels.
private let offeringAgent = """
import { createInterface } from 'node:readline';
import { readFileSync } from 'node:fs';
const send = value => process.stdout.write(JSON.stringify(value) + '\\n');
let servers = [], current, starting;
const configOptions = () => {
  const models = servers.flatMap(server => server.models.map(id => ({ value: server.id + '/' + id, name: id, efforts: server.reasoning[id]?.efforts ?? [] })));
  current = models.find(model => model.value === current)?.value ?? models[0]?.value;
  const efforts = models.find(model => model.value === current)?.efforts ?? [];
  return [{ id: 'model', category: 'model', currentValue: current, options: models.map(({ value, name }) => ({ value, name })) },
    ...(efforts.length ? [{ id: 'thinking', category: 'thought_level', currentValue: efforts[0], options: efforts.map(value => ({ value, name: value })) }] : [])];
};
createInterface({ input: process.stdin }).on('line', line => {
  const message = JSON.parse(line);
  if (process.argv.includes('--control')) {
    const catalog = JSON.parse(readFileSync(new URL('./catalog', import.meta.url), 'utf8'));
    const manifest = new URL('../node_modules/@earendil-works/pi-durable/package.json', import.meta.url);
    const sdkVersion = JSON.parse(readFileSync(manifest, 'utf8')).version;
    send({ result: message.action === 'probe-local-server' ? { url: message.url, ...catalog } : { providers: [], sdkVersion } });
    return process.exit(0);
  }
  if (message.id === 'settings') {
    servers = message.result.settings.localServers ?? [];
    return send({ jsonrpc: '2.0', id: starting, result: { sessionId: '0190a000-0000-7000-8000-00000000000a', configOptions: configOptions() } });
  }
  if (message.id === undefined) return;
  if (message.method === 'session/new') { starting = message.id; return send({ jsonrpc: '2.0', id: 'settings', method: 'woven/settings', params: {} }); }
  if (message.method === 'session/set_config_option') {
    if (message.params.configId === 'model') current = message.params.value;
    return send({ jsonrpc: '2.0', id: message.id, result: { configOptions: configOptions() } });
  }
  send({ jsonrpc: '2.0', id: message.id, result: message.method === 'initialize' ? { protocolVersion: 1, agentCapabilities: { loadSession: true } } : {} });
});
"""

/// A new chat offers a model server's models, by their full ids and with each one's own thinking levels, once the
/// server is connected. No other sign-in is needed, nor a chat or a restart.
@Test(.enabled(if: Resources.node != nil), .timeLimit(.minutes(2)))
func aNewChatOffersAModelServersModelsOnceItIsConnected() async throws {
  let folder = FileManager.default.temporaryDirectory.appendingPathComponent("woven-model-servers-\(UUID().uuidString)")
  defer { try? FileManager.default.removeItem(at: folder) }
  let agent = folder.appendingPathComponent("agent", isDirectory: true)
  let package = agent.appendingPathComponent("node_modules/@earendil-works/pi-durable", isDirectory: true)
  try FileManager.default.createDirectory(at: agent.appendingPathComponent("src"), withIntermediateDirectories: true)
  try FileManager.default.createDirectory(at: package, withIntermediateDirectories: true)
  try #"{"version":"1.0.0"}"#.write(to: package.appendingPathComponent("package.json"), atomically: true, encoding: .utf8)
  try offeringAgent.write(to: agent.appendingPathComponent("src/main.mjs"), atomically: true, encoding: .utf8)
  let model = "hf:magnitudedev/Qwen4-35B-A3B-GGUF/NVFP4/Qwen4-35B-A3B-NVFP4-00001-of-00002.gguf"
  let catalog = agent.appendingPathComponent("src/catalog")
  try """
  {"models":["\(model)","bare"],"contextWindows":{},"reasoning":{"\(model)":{"efforts":["none","low","high","xhigh"],"defaultEffort":"high"}}}
  """.write(to: catalog, atomically: true, encoding: .utf8)

  let socket = "/tmp/wvm-\(UUID().uuidString.prefix(8)).sock"
  var options = WovenServer.Options(dataFolder: folder, socketPath: socket, listen: nil, appVersion: "test", machineName: "test",
                                    tailnet: StandInTailnet(), runtimes: [PiDurableRuntime(dataFolder: folder, agent: agent)],
                                    discoveryInterval: .seconds(3600))
  options.secretStore = FileSecretStore(file: folder.appendingPathComponent("secrets.json"))
  let server = try await WovenServer.start(options)
  defer { server.stopLater() }
  let client = Client(transport: try await connectWebSocket(.unix(path: socket)))
  _ = try await client.open(Hello(role: .ui, machine: Machine(id: "ui", name: "UI"), appVersion: "test"))

  // With nothing to sign in to and no model server, Pi Durable is signed out and offers nothing.
  let initial = try await client.call(ListRuntimes()).first { $0.runtime == .piDurable }
  #expect(initial?.version == "1.0.0")
  #expect(initial?.signedIn == false)
  #expect(try await client.call(GetRuntimeConfiguration(runtime: .piDurable)) == nil)

  let connected = try await client.call(ConnectLocalModelServer(url: "http://127.0.0.1:8/v1", key: "key"))
  let qwen = "\(connected.id)/\(model)"
  #expect(try await client.call(ListRuntimes()).first { $0.runtime == .piDurable }?.signedIn == true)
  #expect(try await eventually {
    (try? await client.call(GetRuntimeConfiguration(runtime: .piDurable)))?.models.map(\.id) == [qwen, "\(connected.id)/bare"]
  })
  // Each model's own levels reach the options new chats choose from.
  let key = RuntimeOptions.setting(.piDurable)
  #expect(try await eventually {
    let levels = ((try? await server.library.setting(key))?.value).flatMap { try? $0.decode(RuntimeOptions.self) }?.modelThinkingLevels
    return levels?[qwen]?.map(\.id) == ["none", "low", "high", "xhigh"] && levels?["\(connected.id)/bare"] == []
  })

  // Connected again once its catalog changed, it offers what it lists now.
  try """
  {"models":["\(model)","added"],"contextWindows":{},"reasoning":{"\(model)":{"efforts":["none","high"],"defaultEffort":"high"}}}
  """.write(to: catalog, atomically: true, encoding: .utf8)
  _ = try await client.call(ConnectLocalModelServer(url: "", key: "", replacing: connected.id))
  #expect(try await eventually {
    let levels = ((try? await server.library.setting(key))?.value).flatMap { try? $0.decode(RuntimeOptions.self) }?.modelThinkingLevels
    return (try? await client.call(GetRuntimeConfiguration(runtime: .piDurable)))?.models.map(\.id) == [qwen, "\(connected.id)/added"]
      && levels?[qwen]?.map(\.id) == ["none", "high"]
  })
}

private func eventually(_ check: () async throws -> Bool) async throws -> Bool {
  for _ in 0..<600 {
    if try await check() { return true }
    try await Task.sleep(for: .milliseconds(50))
  }
  return false
}

/// A machine joining later can run both servers already configured elsewhere.
@Test(.enabled(if: Resources.node != nil), .timeLimit(.minutes(2)))
func tailnetModelServersReachNewMachinesAndRemainEditableFromEitherSide() async throws {
  let root = FileManager.default.temporaryDirectory.appendingPathComponent("woven-model-sync-\(UUID())")
  defer { try? FileManager.default.removeItem(at: root) }
  let agent = root.appendingPathComponent("agent")
  let package = agent.appendingPathComponent("node_modules/@earendil-works/pi-durable")
  try FileManager.default.createDirectory(at: agent.appendingPathComponent("src"), withIntermediateDirectories: true)
  try FileManager.default.createDirectory(at: package, withIntermediateDirectories: true)
  try #"{"version":"1.0.0"}"#.write(to: package.appendingPathComponent("package.json"), atomically: true, encoding: .utf8)
  try offeringAgent.write(to: agent.appendingPathComponent("src/main.mjs"), atomically: true, encoding: .utf8)
  try #"{"models":["chat"],"contextWindows":{"chat":4096},"maxOutputTokens":{"chat":512}}"#
    .write(to: agent.appendingPathComponent("src/catalog"), atomically: true, encoding: .utf8)

  let address = [100, 70, 1, 20].map(String.init).joined(separator: ".")
  let existing = LocalModelServer(id: "local-server-" + UUID().uuidString.lowercased(), url: "http://\(address):8000/v1",
                                  models: ["existing"], verifiedAt: Date(timeIntervalSince1970: 100),
                                  contextWindows: ["existing": 4096], maxOutputTokens: ["existing": 512])
  var loopback = existing
  loopback.id = "local-server-" + UUID().uuidString.lowercased()
  loopback.url = "http://localhost:8000/v1"
  let store = FileSecretStore(file: root.appendingPathComponent("mini/secrets.json"))
  try store.write("local-model-servers", JSONEncoder().encode([SavedModelServer(server: existing, key: "private-test-value"),
                                                              SavedModelServer(server: loopback, key: "loopback-only")]))
  func start(_ name: String, _ tailnet: StandInTailnet) async throws -> (WovenServer, Client) {
    let folder = root.appendingPathComponent(name)
    let socket = "/tmp/wvm-\(UUID().uuidString.prefix(8)).sock"
    var options = WovenServer.Options(dataFolder: folder, socketPath: socket, listen: ("127.0.0.1", 0), appVersion: "test",
                                      machineName: name, tailnet: tailnet, runtimes: [PiDurableRuntime(dataFolder: folder, agent: agent)],
                                      discoveryInterval: .seconds(3600))
    options.secretStore = FileSecretStore(file: folder.appendingPathComponent("secrets.json"))
    let server = try await WovenServer.start(options)
    let client = Client(transport: try await connectWebSocket(.unix(path: socket)))
    _ = try await client.open(Hello(role: .ui, machine: Machine(id: "ui", name: "UI"), appVersion: "test"))
    return (server, client)
  }

  let miniNet = StandInTailnet(), airNet = StandInTailnet()
  let (mini, a) = try await start("mini", miniNet)
  let added = try await a.call(ConnectLocalModelServer(url: "https://studio.example.ts.net/v1", key: "another-private-value"))
  let (air, b) = try await start("air", airNet)
  #expect(try await b.call(ListLocalModelServers()).isEmpty)
  miniNet.setMachines([TailnetMachine(name: "air", host: "127.0.0.1", port: air.port!)])
  airNet.setMachines([TailnetMachine(name: "mini", host: "127.0.0.1", port: mini.port!)])
  await mini.discoverMachines()
  await air.discoverMachines()
  #expect(try await eventually { try await b.call(ListLocalModelServers()).count == 2 })
  let list = try await b.call(ListLocalModelServers())
  #expect(list.contains(existing))
  #expect(Set(list.map(\.id)) == [existing.id, added.id])
  #expect(try await eventually {
    let options = try await b.call(GetRuntimeConfiguration(runtime: .piDurable))
    return Set(options?.models.map(\.id) ?? []) == ["\(existing.id)/existing", "\(added.id)/chat"]
  })
  #expect(await air.secretsForTests.piCredentials()[existing.id]?["key"] == .string("private-test-value"))
  #expect(try await air.secretsForTests.apiKeys().isEmpty)
  let page = try await mini.library.pull(after: 0)
  for row in page.rows {
    for value in row.values.values {
      let data: Data
      switch value {
      case .blob(let bytes): data = bytes
      case .text(let text): data = Data(text.utf8)
      default: continue
      }
      for secret in ["private-test-value", "another-private-value", "loopback-only"] {
        #expect(data.range(of: Data(secret.utf8)) == nil)
      }
    }
  }

  _ = try await b.call(SetLocalModelLimit(id: added.id, model: "chat", limit: .contextWindow, tokens: 8192))
  _ = try await b.call(ConnectLocalModelServer(url: "", key: "replaced", replacing: added.id))
  #expect(try await eventually {
    let entries = try await mini.secretsForTests.localModelServers()
    return entries.contains { $0.server.id == added.id && $0.key == "replaced" && $0.server.contextWindows == ["chat": 8192] }
  })
  _ = try await b.call(RemoveLocalModelServer(id: existing.id))
  #expect(try await eventually { try await a.call(ListLocalModelServers()).count == 2 })
  #expect(await mini.secretsForTests.piCredentials()[existing.id] == nil)
  #expect(try await mini.library.rows("model_server_keys", where: "server_id", is: .text(existing.id)).isEmpty)
  await air.stop()
  await mini.stop()
}

@Test func onlyUnambiguousTailnetAddressesShareModelServerCredentials() async {
  let address = [100, 100, 1, 5].map(String.init).joined(separator: ".")
  #expect(modelServerBase("http://[FD7A:115C:A1E0:0:0:0:0:1]/v1") == "http://[fd7a:115c:a1e0::1]/v1")
  #expect(modelServerBase("http://\(address):9000/v1/./") == "http://\(address):9000/v1")
  let short = "http://workstation:8000/v1"
  #expect(await modelServerAddress(short) { _ in [address] } == "http://\(address):8000/v1")
  #expect(await modelServerAddress(short) { _ in [address, "127.0.0.1"] } == short)
  #expect(tailnetModelURL("http://[fd7a:115c:a1e0::1]/v1") != nil)
  for url in ["http://localhost/v1", "http://127.0.0.1/v1", "http://[::1]/v1", "http://workstation.local/v1",
              "http://studio.example.ts.net.invalid/v1", "http://studio.example.ts.net/v1?key=test"] {
    #expect(tailnetModelURL(url) == nil)
  }
}

@Test func offlineCatalogChangesCannotUndoModelServerEditsOrReviveADeletedServer() async throws {
  let root = FileManager.default.temporaryDirectory.appendingPathComponent("woven-model-sync-\(UUID())")
  defer { try? FileManager.default.removeItem(at: root) }
  let a = try await Library.open(folder: root.appendingPathComponent("a"), machineName: "A")
  let b = try await Library.open(folder: root.appendingPathComponent("b"), machineName: "B")
  let first = try await Secrets.open(library: a, store: FileSecretStore(file: a.folder.appendingPathComponent("secrets.json")))
  let second = try await Secrets.open(library: b, store: FileSecretStore(file: b.folder.appendingPathComponent("secrets.json")))
  try await a.apply(b.pull(after: 0), from: b.machineID)
  let server = LocalModelServer(id: "local-server-" + UUID().uuidString.lowercased(), url: "https://models.example.ts.net/v1",
                                models: ["chat"], verifiedAt: Date())
  let entry = SavedModelServer(server: server, key: "original")
  try await first.updateLocalModelServers { $0.append(entry) }
  try await b.apply(a.pull(after: 0), from: a.machineID)

  // One machine can be offline or lack access to the shared server.
  try await second.applyLocalCatalogs([.null], for: [entry])
  #expect(try await second.localModelServers() == [entry])

  // B sees a different catalog while A has replaced the key and set an override.
  try await first.updateLocalModelServers {
    $0[0].server.contextWindows = ["chat": 8192]
    $0[0].key = "replacement"
  }
  try await second.updateLocalModelServers { $0[0].server.models.append("other") }
  try await a.apply(b.pull(after: 0), from: b.machineID)
  try await b.apply(a.pull(after: 0), from: a.machineID)
  let after = try #require(try await second.localModelServers().first)
  #expect(after.server.contextWindows == ["chat": 8192] && after.key == "replacement")
  #expect(after.server.models == ["chat", "other"])
  #expect(try await first.localModelServers() == [after])

  try await first.updateLocalModelServers { $0.removeAll() }
  try await second.updateLocalModelServers { $0[0].key = "late" }
  try await a.apply(b.pull(after: 0), from: b.machineID)
  try await b.apply(a.pull(after: 0), from: a.machineID)
  #expect(try await first.localModelServers().isEmpty)
  #expect(try await second.localModelServers().isEmpty)
  #expect(try await b.rows("model_server_keys").isEmpty)
  await a.close()
  await b.close()
}

/// A failed cleanup must leave the committed server authoritative, including
/// after it was removed on another machine before the next attempt.
private struct RefusingCleanup: SecretStore {
  let store: FileSecretStore
  func read(_ name: String) throws -> Data? { try store.read(name) }
  func write(_ name: String, _ data: Data?) throws {
    if name == "local-model-servers" { throw CocoaError(.fileWriteNoPermission) }
    try store.write(name, data)
  }
}

@Test func savedShortNamesWaitForMagicDNSAndRetryFailedCleanup() async throws {
  let folder = FileManager.default.temporaryDirectory.appendingPathComponent("woven-model-retry-\(UUID())")
  defer { try? FileManager.default.removeItem(at: folder) }
  let library = try await Library.open(folder: folder, machineName: "Mini")
  let store = FileSecretStore(file: folder.appendingPathComponent("secrets.json"))
  let server = LocalModelServer(id: "local-server-" + UUID().uuidString.lowercased(), url: "http://studio:8000/v1",
                                models: ["chat"], verifiedAt: Date())
  let original = SavedModelServer(server: server, key: "before-sync")
  try store.write("local-model-servers", JSONEncoder().encode([original]))
  let first = try await Secrets.open(library: library, store: RefusingCleanup(store: store))
  #expect(await first.shareModelServers { _ in [] })
  #expect(try await first.localModelServers() == [original])
  #expect(try await library.rows("model_servers").isEmpty)
  let address = [100, 80, 1, 2].map(String.init).joined(separator: ".")
  #expect(await first.shareModelServers { _ in [address] })
  let list = try await first.localModelServers()
  #expect(list.map(\.server.url) == ["http://\(address):8000/v1"])
  #expect(try store.read("local-model-servers") != nil)
  try await first.updateLocalModelServers { $0.removeAll() }
  #expect(try await first.localModelServers().isEmpty)
  let next = try await Secrets.open(library: library, store: store)
  #expect(await next.shareModelServers { _ in [address] } == false)
  #expect(try store.read("local-model-servers") == nil)
  #expect(try await next.localModelServers().isEmpty)
  await library.close()
}

@Test func modelServerKeysCanArriveLastAndConcurrentReplacementsConverge() async throws {
  let folder = FileManager.default.temporaryDirectory.appendingPathComponent("woven-model-keys-\(UUID())")
  defer { try? FileManager.default.removeItem(at: folder) }
  let a = try await Library.open(folder: folder.appendingPathComponent("a"), machineName: "A")
  let b = try await Library.open(folder: folder.appendingPathComponent("b"), machineName: "B")
  let first = try await Secrets.open(library: a, store: FileSecretStore(file: a.folder.appendingPathComponent("secrets.json")))
  let second = try await Secrets.open(library: b, store: FileSecretStore(file: b.folder.appendingPathComponent("secrets.json")))
  try await a.apply(b.pull(after: 0), from: b.machineID)
  let server = LocalModelServer(id: "local-server-" + UUID().uuidString.lowercased(), url: "https://studio.example.ts.net/v1",
                                models: ["chat", "code"], verifiedAt: Date())
  try await first.updateLocalModelServers { $0.append(SavedModelServer(server: server, key: "original")) }
  let page = try await a.pull(after: 0)
  let keys = page.rows.filter { $0.table == "model_server_keys" }
  try await b.apply(SyncPage(rows: page.rows.filter { $0.table != "model_server_keys" }, next: 1, more: true), from: a.machineID)
  #expect(try await second.localModelServers().isEmpty)
  try await b.apply(SyncPage(rows: keys, next: page.next, more: false), from: a.machineID)
  #expect(try await second.localModelServers().first?.server == server)
  try await first.updateLocalModelServers {
    $0[0].server.contextWindows = ["chat": 512]
    $0[0].key = "from-first"
  }
  try await second.updateLocalModelServers {
    $0[0].server.maxOutputTokens = ["code": 256]
    $0[0].key = "from-second"
  }
  try await a.apply(b.pull(after: 0), from: b.machineID)
  try await b.apply(a.pull(after: 0), from: a.machineID)
  let winner = try #require(try await first.localModelServers().first)
  #expect(["from-first", "from-second"].contains(winner.key))
  #expect(winner.server.contextWindows == ["chat": 512])
  #expect(winner.server.maxOutputTokens == ["code": 256])
  #expect(try await second.localModelServers() == [winner])
  #expect(try await eventually { try await a.rows("model_server_keys").count == 2 })
  #expect(try await eventually { try await b.rows("model_server_keys").count == 2 })
  await a.close()
  await b.close()
}
