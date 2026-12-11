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
  #expect(listed.first?.contextWindowSource(of: "old") == .unknown)
  #expect(listed.first?.effectiveContextWindow(of: "old") == LocalModelServer.unknownContextWindow)
  #expect(listed.first?.displayName(of: "old") == "old")

  // One model reports 65,536 tokens and its name; the other, like OpenAI's catalog, only its id.
  try #"{"models":["qwen-64k","bare"],"contextWindows":{"qwen-64k":65536,"bare":0},"names":{"qwen-64k":" Qwen 64K ","bare":"bare"}}"#
    .write(to: catalog, atomically: true, encoding: .utf8)
  var connected = try await client.call(ConnectLocalModelServer(url: "http://127.0.0.1:8/v1", key: "key"))
  #expect(connected.reportedContextWindows == ["qwen-64k": 65536])
  #expect(connected.reportedNames == ["qwen-64k": "Qwen 64K"])
  #expect(connected.displayName(of: "qwen-64k") == "Qwen 64K")
  #expect(connected.displayName(of: "bare") == "bare")
  #expect(connected.contextWindowSource(of: "qwen-64k") == .reported)
  #expect(connected.contextWindow(of: "qwen-64k") == 65536)
  #expect(connected.contextWindow(of: "bare") == nil)

  // The person gives the id-only model its window; a count that is not one, or a model not listed, is refused.
  connected = try await client.call(SetLocalModelContextWindow(id: connected.id, model: "bare", tokens: 32768))
  #expect(connected.contextWindow(of: "bare") == 32768)
  #expect(connected.contextWindowSource(of: "bare") == .override)
  await #expect(throws: (any Error).self) { try await client.call(SetLocalModelContextWindow(id: connected.id, model: "bare", tokens: 0)) }
  await #expect(throws: (any Error).self) { try await client.call(SetLocalModelContextWindow(id: connected.id, model: "gone", tokens: 4096)) }

  // Checking again takes the catalog afresh, names included, and keeps what the person set.
  try #"{"models":["qwen-64k","bare"],"contextWindows":{"qwen-64k":131072},"names":{"bare":"Bare Model"}}"#.write(to: catalog, atomically: true, encoding: .utf8)
  connected = try await client.call(ConnectLocalModelServer(url: "", key: "", replacing: connected.id))
  #expect(connected.reportedContextWindows == ["qwen-64k": 131072])
  #expect(connected.contextWindows == ["bare": 32768])
  #expect(connected.reportedNames == ["bare": "Bare Model"])

  // Pi Durable is given each model's name and window as Settings shows them: the small default for one without any.
  let pi = await server.secretsForTests.piLocalServers().array ?? []
  #expect(pi.first { $0["id"]?.string == earlier }?["contextWindows"] == .object(["old": .integer(16384)]))
  #expect(pi.first { $0["id"]?.string == connected.id }?["contextWindows"] == .object(["qwen-64k": .integer(131072), "bare": .integer(32768)]))
  #expect(pi.first { $0["id"]?.string == connected.id }?["names"] == .object(["qwen-64k": .string("qwen 64k"), "bare": .string("Bare Model")]))

  // Clearing the window the person set leaves the model without one again.
  connected = try await client.call(SetLocalModelContextWindow(id: connected.id, model: "bare", tokens: nil))
  #expect(connected.contextWindows == nil)
  #expect(connected.contextWindow(of: "bare") == nil)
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
