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
