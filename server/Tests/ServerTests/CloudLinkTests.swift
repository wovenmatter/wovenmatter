import Foundation
import NIOHTTP1
import Testing
import WovenLibrary
import WovenProtocol
@testable import WovenServerKit

private let appVersion = "test"
private let key = Data((0..<32).map { UInt8($0) })

private func headers(_ values: [String: String]) -> HTTPHeaders {
  var headers = HTTPHeaders()
  for (name, value) in values { headers.add(name: name, value: value) }
  return headers
}

@Test func aLinkProofIsAdmittedOnceAndOnlyWithItsKeyAndTime() {
  let gate = CloudLinkGate(key: key)
  let (proof, reply) = CloudLinkProof.headers(key: key, role: .peer, machine: "mac-1")
  let admitted = gate.admit(headers(proof))
  #expect(admitted == CloudLinkGate.Admitted(role: .peer, machine: "mac-1", reply: reply))
  // The same headers again are a replay.
  #expect(gate.admit(headers(proof)) == nil)

  // Another key, a changed role or machine, or a time outside the window.
  let other = Data(repeating: 7, count: 32)
  #expect(gate.admit(headers(CloudLinkProof.headers(key: other, role: .peer, machine: "mac-1").headers)) == nil)
  var changed = CloudLinkProof.headers(key: key, role: .peer, machine: "mac-1").headers
  changed[CloudLinkProof.roleHeader] = "reverse"
  #expect(gate.admit(headers(changed)) == nil)
  changed = CloudLinkProof.headers(key: key, role: .peer, machine: "mac-1").headers
  changed[CloudLinkProof.machineHeader] = "mac-2"
  #expect(gate.admit(headers(changed)) == nil)
  let stale = CloudLinkProof.headers(key: key, role: .ui, machine: "mac-1", now: Date().addingTimeInterval(-600)).headers
  #expect(gate.admit(headers(stale)) == nil)
  #expect(gate.admit(HTTPHeaders()) == nil)
}

@Test func aLinkReplyIsBoundToItsProof() {
  let first = CloudLinkProof.headers(key: key, role: .peer, machine: "mac-1")
  let second = CloudLinkProof.headers(key: key, role: .peer, machine: "mac-1")
  let proof = first.headers[CloudLinkProof.proofHeader]!
  #expect(CloudLinkProof.isReply(first.reply, key: key, proof: proof))
  #expect(!CloudLinkProof.isReply(second.reply, key: key, proof: proof))
  #expect(!CloudLinkProof.isReply(nil, key: key, proof: proof))
}

@Test func aCloudWorkspaceReadsItsLinkKeyFromItsFile() throws {
  let file = FileManager.default.temporaryDirectory.appendingPathComponent("link-\(UUID().uuidString).key")
  defer { try? FileManager.default.removeItem(at: file) }
  try Data((key.base64EncodedString() + "\n").utf8).write(to: file)
  _ = try CloudLinkHost(keyFile: file, listen: ("127.0.0.1", 0))
  try Data("c2hvcnQ=\n".utf8).write(to: file)
  #expect(throws: ProtocolError.self) { _ = try CloudLinkHost(keyFile: file, listen: ("127.0.0.1", 0)) }
}

/// A server with its own temporary data folder and a short socket path.
private struct LinkServer {
  let server: WovenServer
  let socket: String

  static func start(name: String, configure: (inout WovenServer.Options) -> Void) async throws -> LinkServer {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("woven-server-\(UUID().uuidString)")
    let socket = "/tmp/wvt-\(UUID().uuidString.prefix(8)).sock"
    var options = WovenServer.Options(
      dataFolder: folder, socketPath: socket, listen: nil, appVersion: appVersion,
      machineName: name, tailnet: StandInTailnet(), runtimes: [StandInRuntime()], discoveryInterval: .seconds(3600))
    options.secretStore = FileSecretStore(file: folder.appendingPathComponent("secrets.json"))
    configure(&options)
    return LinkServer(server: try await WovenServer.start(options), socket: socket)
  }

  func connect() async throws -> Client {
    let client = Client(transport: try await connectWebSocket(.unix(path: socket)))
    _ = try await client.open(Hello(role: .ui, machine: Machine(id: "ui", name: "UI"), appVersion: appVersion))
    return client
  }
}

private func waitUntil(_ condition: () async throws -> Bool) async throws {
  for _ in 0..<400 {
    if try await condition() { return }
    try await Task.sleep(for: .milliseconds(25))
  }
  Issue.record("Timed out")
}

/// A Mac with no tailnet and a cloud workspace reached only over its link:
/// each pulls from the other, each sees the other online, and the Mac's UI
/// reaches the workspace with a pass its own server gives it.
@Test(.timeLimit(.minutes(1)))
func aMacAndACloudWorkspaceSyncBothWaysOverOnlyTheLink() async throws {
  let host = CloudLinkHost(key: key, listen: ("127.0.0.1", 0))
  let cloud = try await LinkServer.start(name: "Cloud") { options in
    options.tailnet = host
    options.cloudLink = host
    options.cloudPlacement = ("starter", "sb-test")
  }
  let mac = try await LinkServer.start(name: "Mac") { options in
    options.dialLink = plainLinkDialer
  }
  defer { cloud.server.stopLater(); mac.server.stopLater() }
  let port = try #require(cloud.server.linkPort)
  try await mac.server.secretsForTests.setCloudLink(Secrets.CloudLink(url: "ws://127.0.0.1:\(port)/", key: key), of: "sb-test")
  await mac.server.retryMachinesNow()

  let onMac = try await mac.connect()
  let onCloud = try await cloud.connect()
  try await waitUntil {
    try await onMac.call(ListMachines()).contains { $0.machine.id == cloud.server.machineID && $0.online && $0.machine.cloudPlan == "starter" }
  }
  try await waitUntil {
    try await onCloud.call(ListMachines()).contains { $0.machine.id == mac.server.machineID && $0.online }
  }

  // The Mac's UI connects straight to the workspace with a pass, once. A
  // pass needs the workspace's row, which may arrive just after its hello.
  var given: CloudLinkPass?
  try await waitUntil {
    given = try? await onMac.call(CloudLinkTicket(machineID: cloud.server.machineID))
    return given != nil
  }
  let pass = try #require(given)
  let url = try #require(URL(string: pass.url))
  let (transport, reply) = try await plainLinkDialer(url, pass.headers)
  #expect(reply[pass.replyHeader.lowercased()] == pass.replyValue)
  let ui = Client(transport: transport)
  let remote = try await ui.open(Hello(role: .ui, machine: Machine(id: "ui-mac", name: "UI"), appVersion: appVersion))
  #expect(remote.machine.id == cloud.server.machineID)
  await ui.close()
  await #expect(throws: (any Error).self) { _ = try await plainLinkDialer(url, pass.headers) }

  // Without the key nobody is upgraded.
  let forged = CloudLinkProof.headers(key: Data(repeating: 9, count: 32), role: .reverse, machine: "intruder").headers
  await #expect(throws: (any Error).self) { _ = try await plainLinkDialer(url, forged) }
}

@Test(.timeLimit(.minutes(1)))
func onlyTheUIOnThisMacIsGivenAPassOrTheBoatKey() async throws {
  let mac = try await LinkServer.start(name: "Mac") { options in
    options.dialLink = plainLinkDialer
  }
  defer { mac.server.stopLater() }
  let peer = Client(transport: try await connectWebSocket(.unix(path: mac.socket)))
  _ = try await peer.open(Hello(role: .server, machine: Machine(id: "peer", name: "Peer"), appVersion: appVersion))
  let refused = await #expect(throws: ProtocolError.self) { _ = try await peer.call(CloudAccount()) }
  #expect(refused?.code == .refused)

  let ui = try await mac.connect()
  #expect(try await ui.call(CloudAccount()).hasBoatAPIKey == false)
  _ = try await ui.call(SetBoatAPIKey(key: "  boat-key  "))
  #expect(try await ui.call(CloudAccount()).hasBoatAPIKey)
  // The key is this Mac's alone: never a sealed secret, so never an API key a runtime is given.
  #expect(try await mac.server.secretsForTests.apiKeys().isEmpty)
}

@Test func cloudLinkSecretsAreNeverGivenToRuntimesAsAPIKeys() async throws {
  let mac = try await LinkServer.start(name: "Mac") { _ in }
  defer { mac.server.stopLater() }
  try await mac.server.secretsForTests.setCloudLink(Secrets.CloudLink(url: "wss://example.invalid/", key: key), of: "sb-1")
  #expect(try await mac.server.secretsForTests.cloudLinks().keys.sorted() == ["sb-1"])
  #expect(try await mac.server.secretsForTests.apiKeys().isEmpty)
}

/// A create record left after its workspace joined (the clear was lost) is
/// cleared at the next start, and the workspace is never touched.
@Test(.timeLimit(.minutes(1)))
func aLeftoverCreateRecordNeverDeletesAWorkspaceThatJoined() async throws {
  let server = try await LinkServer.start(name: "Joined") { options in
    options.cloudPlacement = ("starter", "sb-joined")
  }
  defer { server.server.stopLater() }
  let secrets = server.server.secretsForTests
  // A boat key is held, so only finding the row keeps the workspace.
  try await secrets.setBoatAPIKey("boat-key")
  try await secrets.setPendingCloudCreate(Secrets.PendingCloudCreate(
    idempotencyKey: "key", plan: "starter", name: "Cloud Starter", askedAt: Date(),
    keyID: Secrets.boatKeyID(of: "boat-key"), sandbox: "sb-joined"))
  #expect(await settlePendingCreate(secrets: secrets, library: server.server.library) == nil)
  #expect(try await secrets.pendingCloudCreate() == nil)
}

@Test(.timeLimit(.minutes(1)))
func aCreateRecordWithoutTheBoatKeyIsDroppedWithWhatToDelete() async throws {
  let server = try await LinkServer.start(name: "Mac") { _ in }
  defer { server.server.stopLater() }
  let secrets = server.server.secretsForTests
  try await secrets.setPendingCloudCreate(Secrets.PendingCloudCreate(
    idempotencyKey: "key", plan: "starter", name: "Cloud Starter", askedAt: Date(),
    keyID: Secrets.boatKeyID(of: "boat-key"), sandbox: "sb-gone"))
  let left = await settlePendingCreate(secrets: secrets, library: server.server.library)
  #expect(left?.contains("sb-gone") == true)
  #expect(try await secrets.pendingCloudCreate() == nil)
}

/// A record made with another boat key is never cleaned up with this one,
/// where its machine may look gone: the person is told what to delete.
@Test(.timeLimit(.minutes(1)))
func aCreateRecordMadeWithAnotherBoatKeyIsDroppedWithWhatToDelete() async throws {
  let server = try await LinkServer.start(name: "Mac") { _ in }
  defer { server.server.stopLater() }
  let secrets = server.server.secretsForTests
  try await secrets.setBoatAPIKey("new-key")
  try await secrets.setPendingCloudCreate(Secrets.PendingCloudCreate(
    idempotencyKey: "key", plan: "starter", name: "Cloud Starter", askedAt: Date(),
    keyID: Secrets.boatKeyID(of: "old-key"), sandbox: "sb-old"))
  #expect(Secrets.boatKeyID(of: "old-key") != Secrets.boatKeyID(of: "new-key"))
  let left = await settlePendingCreate(secrets: secrets, library: server.server.library)
  #expect(left?.contains("sb-old") == true)
  #expect(try await secrets.pendingCloudCreate() == nil)
}
