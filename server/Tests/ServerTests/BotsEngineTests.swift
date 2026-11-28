import Foundation
import Synchronization
import Testing
import WovenProtocol
@testable import WovenServerKit

/// sudo as the Linux engine sees it: asking for `password` (none when nil),
/// with the installer's result. Nothing runs as root.
private final class StandInSudo: Sendable {
  let password: String?
  let installer: BotsEngineSudo.Result
  private let recorded = Mutex<[(arguments: [String], password: String?)]>([])

  init(password: String?, installer: BotsEngineSudo.Result = .init(status: 0, errors: "")) {
    self.password = password
    self.installer = installer
  }

  var calls: [(arguments: [String], password: String?)] { recorded.withLock { $0 } }
  /// The calls past the password checks.
  var commands: [(arguments: [String], password: String?)] { calls.filter { $0.arguments != ["true"] } }

  var sudo: BotsEngineSudo {
    BotsEngineSudo(python: { "/usr/bin/python3" }, run: { arguments, given in
      self.recorded.withLock { $0.append((arguments, given)) }
      guard self.password == nil || given == self.password else {
        return .init(status: 1, errors: given == nil ? "sudo: a password is required\n"
          : "Sorry, try again.\nsudo: no password was provided\nsudo: 1 incorrect password attempt\n")
      }
      return arguments == ["true"] ? .init(status: 0, errors: "") : self.installer
    })
  }
}

private struct EngineFolder {
  let root: URL
  let installer = Resources.root.appending(path: "bots/engine/bots-engine.py")

  init() {
    root = FileManager.default.temporaryDirectory.appendingPathComponent("woven-engine-\(UUID().uuidString)", isDirectory: true)
  }

  func engine(_ sudo: StandInSudo) -> LinuxDockerdBotsEngine {
    LinuxDockerdBotsEngine(instance: "test", root: root.path, sudo: sudo.sudo, installer: installer)
  }

  var helper: URL { root.appending(path: "usr/local/lib/woven-bots-engine-test/bots-engine") }

  /// What the installer leaves: its record of the account, and its root-owned copy.
  func install(user: String = NSUserName(), helper contents: Data) throws {
    let config = root.appending(path: "etc/woven-bots-engine-test/instance.json")
    try FileManager.default.createDirectory(at: config.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data(#"{"user": "\#(user)"}"#.utf8).write(to: config)
    try FileManager.default.createDirectory(at: helper.deletingLastPathComponent(), withIntermediateDirectories: true)
    try contents.write(to: helper)
  }

  func remove() { try? FileManager.default.removeItem(at: root) }
}

@Test func aLinuxEngineIsMissingOutdatedOrCurrent() async throws {
  let folder = EngineFolder()
  defer { folder.remove() }
  let engine = folder.engine(StandInSudo(password: nil))
  #expect(await engine.needs() == .install)
  try folder.install(helper: Data("an earlier installer".utf8))
  #expect(await engine.needs() == .update)
  try folder.install(helper: try Data(contentsOf: folder.installer))
  #expect(await engine.needs() == nil)
  // Another account's engine is not this server's to change.
  try folder.install(user: "someone-else", helper: Data("an earlier installer".utf8))
  #expect(await engine.needs() == nil)
}

@Test func installingRunsTheInstallerWithSudoAndThePasswordOnlyWhenAsked() async throws {
  let folder = EngineFolder()
  defer { folder.remove() }
  let expected = ["/usr/bin/python3", "-I", folder.installer.path, "--instance", "test", "install", "--user", NSUserName(),
                  "--pool", "8589934592", "--disk", "53687091200"]

  let open = StandInSudo(password: nil)
  #expect(await folder.engine(open).needsPassword() == false)
  // A password sudo does not ask for is never passed on.
  try await folder.engine(open).perform(.install, password: "unused", resources: .defaults)
  #expect(open.commands.map(\.arguments) == [expected])
  #expect(open.calls.allSatisfy { $0.password == nil })

  let secret = "s3cret pass"
  let asking = StandInSudo(password: secret)
  let engine = folder.engine(asking)
  #expect(await engine.needsPassword())
  for (given, code) in [(nil, ProtocolError.Code.passwordNeeded), ("nope", .wrongPassword)] {
    do {
      try await engine.perform(.install, password: given, resources: .defaults)
      Issue.record("installed without the password")
    } catch let error as ProtocolError {
      #expect(error.code == code)
    }
  }
  #expect(asking.commands.isEmpty)
  try await engine.perform(.install, password: secret, resources: .defaults)
  #expect(asking.commands.map(\.arguments) == [expected])
  #expect(asking.commands.map(\.password) == [secret])
  #expect(!asking.calls.contains { $0.arguments.contains { $0.contains(secret) } })
}

@Test func anInstallerFailureReportsItsOwnDetailAndNothingElse() async throws {
  let folder = EngineFolder()
  defer { folder.remove() }
  let secret = "s3cret pass"
  let detail = "Docker Engine 29.10.1 could not be downloaded: timed out"
  let failing = StandInSudo(password: secret, installer: .init(status: 69, errors: """
    Downloading…
    {"error": "docker_download_failed", "detail": "\(detail)"}

    """))
  do {
    try await folder.engine(failing).perform(.install, password: secret, resources: .defaults)
    Issue.record("the install did not fail")
  } catch let error as ProtocolError {
    #expect(error.code == .failed)
    #expect(error.message == detail)
  }
  // Whatever else it wrote stays out of the message.
  let crashed = StandInSudo(password: secret, installer: .init(status: 1, errors: "Traceback: \(secret)\n"))
  do {
    try await folder.engine(crashed).perform(.install, password: secret, resources: .defaults)
    Issue.record("the install did not fail")
  } catch let error as ProtocolError {
    #expect(error.message == "The bots' container engine could not be installed (exit 1).")
  }
}

@Test func removingRunsTheInstalledCopyAndNothingWithoutAnEngine() async throws {
  let folder = EngineFolder()
  defer { folder.remove() }
  let sudo = StandInSudo(password: nil)
  let engine = folder.engine(sudo)
  try await engine.perform(.remove, password: nil, resources: .defaults)
  #expect(sudo.calls.isEmpty)
  try folder.install(helper: Data("installed".utf8))
  #expect(await engine.isInstalled())
  try await engine.perform(.remove, password: nil, resources: .defaults)
  #expect(sudo.commands.map(\.arguments) == [["/usr/bin/python3", "-I", folder.helper.path, "--instance", "test", "uninstall"]])
}
