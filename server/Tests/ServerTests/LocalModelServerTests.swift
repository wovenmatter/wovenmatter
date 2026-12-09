import Foundation
import Testing
import WovenLibrary
import WovenProtocol
@testable import WovenServerKit

/// A stand-in for Pi Durable's control process whose server check reports the
/// file `catalog` beside it: its models and their context windows.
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
func modelServerContextWindowsComeFromItsCatalogOrThePersonAndReachPiDurable() async throws {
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
  #expect(listed.first?.contextWindow(of: "old") == nil)

  // One model reports 65,536 tokens; the other, like OpenAI's catalog, only its id.
  try #"{"models":["qwen-64k","bare"],"contextWindows":{"qwen-64k":65536,"bare":0}}"#.write(to: catalog, atomically: true, encoding: .utf8)
  var connected = try await client.call(ConnectLocalModelServer(url: "http://127.0.0.1:8/v1", key: "key"))
  #expect(connected.reportedContextWindows == ["qwen-64k": 65536])
  #expect(connected.contextWindow(of: "qwen-64k") == 65536)
  #expect(connected.contextWindow(of: "bare") == nil)

  // The person gives the id-only model its window; a count that is not one, or a model not listed, is refused.
  connected = try await client.call(SetLocalModelContextWindow(id: connected.id, model: "bare", tokens: 32768))
  #expect(connected.contextWindow(of: "bare") == 32768)
  await #expect(throws: (any Error).self) { try await client.call(SetLocalModelContextWindow(id: connected.id, model: "bare", tokens: 0)) }
  await #expect(throws: (any Error).self) { try await client.call(SetLocalModelContextWindow(id: connected.id, model: "gone", tokens: 4096)) }

  // Checking again takes the catalog afresh and keeps what the person set. This time the server reports
  // reasoning: kept as reported, without names that are not efforts, a default it does not list, or a model it
  // does not list.
  try #"""
  {"models":["qwen-64k","bare"],"contextWindows":{"qwen-64k":131072},"reasoning":{
    "qwen-64k":{"efforts":["none","low","high","xhigh","has space"],"defaultEffort":"high","defaultEnabled":true,"mandatory":false},
    "bare":{"efforts":[],"defaultEffort":"high"},"gone":{"efforts":["low"]}}}
  """#.write(to: catalog, atomically: true, encoding: .utf8)
  connected = try await client.call(ConnectLocalModelServer(url: "", key: "", replacing: connected.id))
  #expect(connected.reportedContextWindows == ["qwen-64k": 131072])
  #expect(connected.contextWindows == ["bare": 32768])
  #expect(connected.reportedReasoning == ["qwen-64k": LocalModelReasoning(efforts: ["none", "low", "high", "xhigh"], defaultEffort: "high",
                                                                          defaultEnabled: true, mandatory: false)])
  #expect(try await client.call(ListLocalModelServers()).first { $0.id == connected.id }?.reportedReasoning == connected.reportedReasoning)

  // Pi Durable is given each known window, and none for a model without one.
  let pi = await server.secretsForTests.piLocalServers().array ?? []
  #expect(pi.first { $0["id"]?.string == earlier }?["contextWindows"] == .object([:]))
  #expect(pi.first { $0["id"]?.string == connected.id }?["contextWindows"] == .object(["qwen-64k": .integer(131072), "bare": .integer(32768)]))
  // And the reasoning each model reported; a server saved before reasoning was kept gives none.
  #expect(pi.first { $0["id"]?.string == earlier }?["reasoning"] == .object([:]))
  #expect(pi.first { $0["id"]?.string == connected.id }?["reasoning"] == .object(["qwen-64k": .object([
    "efforts": .array(["none", "low", "high", "xhigh"].map(JSONValue.string)), "defaultEffort": .string("high"),
    "defaultEnabled": .bool(true), "mandatory": .bool(false)])]))

  // Clearing the window the person set leaves the model without one again.
  connected = try await client.call(SetLocalModelContextWindow(id: connected.id, model: "bare", tokens: nil))
  #expect(connected.contextWindows == nil)
  #expect(connected.contextWindow(of: "bare") == nil)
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
    send({ result: message.action === 'probe-local-server' ? { url: message.url, ...catalog } : { providers: [] } });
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
  #expect(try await client.call(ListRuntimes()).first { $0.runtime == .piDurable }?.signedIn == false)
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
