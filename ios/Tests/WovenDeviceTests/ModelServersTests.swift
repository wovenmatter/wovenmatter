import CryptoKit
import Foundation
import MobileInference
import Testing
import WovenLibrary
import WovenProtocol
@testable import WovenDevice

private struct LocalCatalog: InferenceHTTPTransport {
  func stream(_ request: URLRequest) async throws -> AsyncThrowingStream<InferenceHTTPEvent, any Error> {
    #expect(request.url?.absoluteString == "http://\(dotted(100, 80, 1, 5)):9000/v1/models")
    #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer device-test-key")
    return AsyncThrowingStream {
      $0.yield(.response(200))
      $0.yield(.line(#"{"data":[{"id":"chat","name":"My Chat","context_window":32768,"max_output_tokens":4096}]}"#))
      $0.finish()
    }
  }
}

@Test func tailnetServersConnectOnEitherDeviceAndUseTheKeyForTheSavedAddress() async throws {
  let root = FileManager.default.temporaryDirectory.appendingPathComponent("woven-model-servers-\(UUID())")
  defer { try? FileManager.default.removeItem(at: root) }
  let mac = try await Library.open(folder: root.appendingPathComponent("mac"), machineName: "Mac", platform: .mac)
  let key = Curve25519.KeyAgreement.PrivateKey()
  let desktop = try await SharedModelServers.open(library: mac, privateKey: key)
  let phone = try await Library.open(folder: root.appendingPathComponent("phone"), machineName: "Phone", platform: .iPhone)
  let credentials = Credentials(signedIn: false)
  let mobile = ModelServers(library: phone, credentials: credentials)
  try await phone.apply(mac.pull(after: 0), from: mac.machineID)
  let server = try await mobile.connect(url: "http://\(dotted(100, 80, 1, 5)):9000/v1", key: "device-test-key", replacing: nil, transport: LocalCatalog())
  try await mac.apply(phone.pull(after: 0), from: phone.machineID)
  let entry = try #require(try await desktop.list().first)
  #expect(entry.key == "device-test-key" && entry.server == server)
  #expect(entry.server.reportedContextWindows == ["chat": 32768])
  #expect(entry.server.reportedMaxOutputTokens == ["chat": 4096])

  try await desktop.update { $0[0].server.contextWindows = ["chat": 16384] }
  try await phone.apply(mac.pull(after: 0), from: mac.machineID)
  // Checking again with a blank key always goes to the saved address.
  let checked = try await mobile.connect(url: "http://\(dotted(100, 80, 1, 6))/v1", key: "", replacing: server.id, transport: LocalCatalog())
  #expect(checked.contextWindows == ["chat": 16384])
  try await desktop.update { $0[0].key = "new-desktop-key" }
  try await phone.apply(mac.pull(after: 0), from: mac.machineID)
  #expect(try await mobile.read(connectionID: server.id) == "new-desktop-key")
  #expect(await credentials.read(connectionID: server.id) == nil)
  let providers = Providers(credentials: credentials, catalog: ProviderModelCatalog(directory: root), servers: mobile)
  let model = try #require(await providers.models(refresh: false).first)
  #expect(model.reference == "\(server.id)/chat")
  #expect(model.name == "My Chat" && model.contextWindow == 16384 && model.maxTokens == 4096)
  try await mobile.remove(server.id)
  try await mac.apply(phone.pull(after: 0), from: phone.machineID)
  #expect(try await desktop.list().isEmpty)
  await phone.close()
  await mac.close()
}
