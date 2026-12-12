import Foundation
import Testing
import WovenProtocol
@testable import WovenServerKit

/// The same socket and library across an app replacement. A new UI must
/// reject the old process even when the release name hasn't changed.
@Test(.timeLimit(.minutes(1)))
func aLocalServerMustBeReadyOnTheAppsOwnBuild() async throws {
  let folder = FileManager.default.temporaryDirectory.appendingPathComponent("woven-server-\(UUID().uuidString)")
  defer { try? FileManager.default.removeItem(at: folder) }
  let socket = "/tmp/wva-\(UUID().uuidString.prefix(8)).sock"
  var options = WovenServer.Options(dataFolder: folder, socketPath: socket, listen: nil, appVersion: "release",
                                    machineName: "Mac", tailnet: StandInTailnet(), runtimes: [])
  options.secretStore = FileSecretStore(file: folder.appendingPathComponent("secrets.json"))
  let app = Hello(role: .ui, machine: Machine(id: "ui", name: "App"), appVersion: "release", appBuild: "new")

  func connect() async throws -> Hello {
    let client = Client(transport: try await connectWebSocket(.unix(path: socket)))
    let hello = try await client.open(app)
    await client.close()
    return hello
  }

  options.appBuild = "previous"
  let previous = try await WovenServer.start(options)
  let old = try await connect()
  #expect(!old.isServer(for: app))
  await previous.stop()

  options.appBuild = app.appBuild
  let replacement = try await WovenServer.start(options)
  let fresh = try await connect()
  let reconnected = try await connect()
  await replacement.stop()
  #expect(fresh.isServer(for: app))
  #expect(fresh.machine.id == old.machine.id)
  #expect(fresh.serverID != old.serverID)
  #expect(fresh.serverID == reconnected.serverID)
  #expect(fresh.startedAt != nil && fresh.startedAt == reconnected.startedAt)
  var anotherRelease = app
  anotherRelease.appVersion = "different"
  #expect(!fresh.isServer(for: anotherRelease))
}

@Test func installationChecksActiveWorkAndClosesAdmissionOnlyDuringReplacement() throws {
  let board = RunBoard()
  board.set(SessionRunState(sessionID: "active", run: .running))
  #expect(throws: ProtocolError.self) { try board.checkUpdate(confirmed: false, reserving: true) }
  try board.admit()
  #expect(throws: ProtocolError.self) { try board.checkUpdate(confirmed: true, reserving: true) }
  board.admitted()
  board.set(SessionRunState(sessionID: "active", run: .idle))
  try board.checkUpdate(confirmed: false, reserving: false)
  try board.admit()
  board.admitted()
  try board.checkUpdate(confirmed: false, reserving: true)
  #expect(throws: ProtocolError.self) { try board.admit() }
}
