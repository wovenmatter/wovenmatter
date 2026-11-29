import Foundation
import Synchronization
import Testing
import WovenLibrary
import WovenProtocol
@testable import WovenServerKit

/// The two sudo implementations, by what each writes under `LANG=C`: sudo,
/// and sudo-rs (Ubuntu's default from 26.04), whose messages are those of
/// its `src/common/error.rs` and `src/sudo/pam.rs`.
private enum Sudo: CaseIterable {
  case sudo, sudoRS

  /// `sudo -n` for a command that needs a password.
  var passwordRequired: String {
    self == .sudo ? "sudo: a password is required\n" : "sudo: interactive authentication is required\n"
  }
  /// `sudo -S` given a wrong password, then nothing more on standard input.
  var wrongPassword: String {
    self == .sudo ? "Sorry, try again.\nsudo: no password was provided\nsudo: 1 incorrect password attempt\n"
      : "Authentication failed, try again.\nsudo: maximum 3 incorrect authentication attempts\n"
  }
  /// Running a command the rules do not allow: sudo's denial, and sudo-rs's
  /// `Error::Authorization`.
  var notAllowed: String {
    self == .sudo ? "Sorry, user \(NSUserName()) is not allowed to execute '/usr/bin/python3 -I x install' as root on box.\n"
      : "sudo: I'm sorry \(NSUserName()). I'm afraid I can't do that\n"
  }
}

/// sudo as the Linux engine sees it: asking for `password` (none when nil),
/// then giving the command's result. Nothing runs as root.
private final class StandInSudo: Sendable {
  let password: String?
  let command: BotsEngineSudo.Result
  let flavour: Sudo
  private let recorded = Mutex<[(arguments: [String], password: String?)]>([])

  init(password: String?, command: BotsEngineSudo.Result = .init(status: 0, errors: ""), flavour: Sudo = .sudo) {
    self.password = password
    self.command = command
    self.flavour = flavour
  }

  var calls: [(arguments: [String], password: String?)] { recorded.withLock { $0 } }

  var sudo: BotsEngineSudo {
    BotsEngineSudo(python: { "/usr/bin/python3" }, run: { arguments, given in
      self.recorded.withLock { $0.append((arguments, given)) }
      if let password = self.password, given != password {
        return .init(status: 1, errors: given == nil ? self.flavour.passwordRequired : self.flavour.wrongPassword)
      }
      return self.command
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

  /// What the installer leaves: its record of the account, its root-owned
  /// copy, and, once it has finished, that copy's digest.
  func install(user: String = NSUserName(), helper contents: Data, finished: String? = nil) throws {
    let config = root.appending(path: "etc/woven-bots-engine-test/instance.json")
    try FileManager.default.createDirectory(at: config.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data(#"{"user": "\#(user)"}"#.utf8).write(to: config)
    try FileManager.default.createDirectory(at: helper.deletingLastPathComponent(), withIntermediateDirectories: true)
    try contents.write(to: helper)
    let state = root.appending(path: "var/lib/woven-bots-engine-test/state/state.json")
    try FileManager.default.createDirectory(at: state.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data((finished.map { #"{"installedHelper": "\#($0)"}"# } ?? "{}").utf8).write(to: state)
  }

  func remove() { try? FileManager.default.removeItem(at: root) }
}

@Test func aLinuxEngineIsMissingUnfinishedOutdatedOrCurrent() async throws {
  let folder = EngineFolder()
  defer { folder.remove() }
  let engine = folder.engine(StandInSudo(password: nil))
  let carried = try Data(contentsOf: folder.installer)
  #expect(await engine.needs() == .install)
  try folder.install(helper: Data("an earlier installer".utf8), finished: Library.digest(of: Data("an earlier installer".utf8)))
  #expect(await engine.needs() == .update)
  // An install that stopped after writing its copy has not finished.
  try folder.install(helper: carried)
  #expect(await engine.needs() == .install)
  try folder.install(helper: carried, finished: Library.digest(of: carried))
  #expect(await engine.needs() == nil)
  // Another account's engine is not this server's to change or remove.
  try folder.install(user: "someone-else", helper: Data("an earlier installer".utf8))
  #expect(await engine.needs() == nil)
  #expect(await engine.isInstalled() == false)
  // Nothing to install there, yet not ready for the bots: it says why.
  await #expect(throws: ProtocolError.self) { try await engine.checkReady() }
  try folder.install(helper: carried, finished: Library.digest(of: carried))
  await #expect(throws: ProtocolError.self) { try await engine.checkReady() }
}

@Test func sudoIsGivenThePasswordOnlyForTheCommandThatAskedForIt() async throws {
  let folder = EngineFolder()
  defer { folder.remove() }
  let expected = ["/usr/bin/python3", "-I", folder.installer.path, "--instance", "test", "install", "--user", NSUserName(),
                  "--pool", "8589934592", "--disk", "53687091200"]

  // A command sudo lets run without a password is never given one.
  let open = StandInSudo(password: nil)
  try await folder.engine(open).perform(.install, password: "unused", resources: .defaults)
  #expect(open.calls.map(\.arguments) == [expected])
  #expect(open.calls.allSatisfy { $0.password == nil })

  let secret = "s3cret pass"
  for flavour in Sudo.allCases {
    let asking = StandInSudo(password: secret, flavour: flavour)
    let engine = folder.engine(asking)
    for (given, code) in [(nil, ProtocolError.Code.passwordNeeded), ("nope", .wrongPassword)] {
      do {
        try await engine.perform(.install, password: given, resources: .defaults)
        Issue.record("installed without the password (\(flavour))")
      } catch let error as ProtocolError {
        #expect(error.code == code, "\(flavour)")
      }
    }
    let before = asking.calls.count
    try await engine.perform(.install, password: secret, resources: .defaults)
    // The command itself, once without the password and once with it.
    #expect(asking.calls.dropFirst(before).map(\.arguments) == [expected, expected])
    #expect(asking.calls.dropFirst(before).map(\.password) == [nil, secret])
    #expect(!asking.calls.contains { $0.arguments.contains { $0.contains(secret) } })
  }
}

@Test func aFailureSaysWhoRefusedAndNothingElse() async throws {
  let folder = EngineFolder()
  defer { folder.remove() }
  let secret = "s3cret pass"
  func failure(_ command: BotsEngineSudo.Result) async -> ProtocolError? {
    do {
      try await folder.engine(StandInSudo(password: secret, command: command)).perform(.install, password: secret, resources: .defaults)
    } catch let error as ProtocolError {
      return error
    } catch {}
    return nil
  }
  let detail = "Docker Engine 29.10.1 could not be downloaded: timed out"
  #expect(await failure(.init(status: 69, errors: "Downloading…\n{\"error\": \"docker_download_failed\", \"detail\": \"\(detail)\"}\n"))?
    .message == detail)
  let refused = "The account \(NSUserName()) may not run the bots' engine installer with sudo on this machine."
  #expect(await failure(.init(status: 1, errors: "\(NSUserName()) is not in the sudoers file.\n"))?.message == refused)
  // sudo's host policy.
  #expect(await failure(.init(status: 1, errors: "\(NSUserName()) is not allowed to run sudo on box.  This incident has been reported to the administrator.\n"))?
    .message == refused)
  for flavour in Sudo.allCases {
    #expect(await failure(.init(status: 1, errors: flavour.notAllowed))?.message == refused, "\(flavour)")
  }
  #expect(await failure(.init(status: 1, errors: "sudo: PAM account management error: Authentication service cannot retrieve authentication info\n"))?
    .message.hasPrefix("sudo refused to install the bots' container engine: PAM account management error") == true)
  #expect(await failure(.init(status: -1, errors: "", timedOut: true))?.message
    == "The bots' container engine has taken over 30 minutes to install. It may still be finishing; check again later.")
  // Whatever else the command wrote stays out of the message.
  #expect(await failure(.init(status: 1, errors: "Traceback: \(secret)\n"))?.message
    == "The bots' container engine did not install (exit 1).")
}

@Test func removingRunsTheInstalledCopyForThisAccountAndNothingWithoutAnEngine() async throws {
  let folder = EngineFolder()
  defer { folder.remove() }
  let sudo = StandInSudo(password: nil)
  let engine = folder.engine(sudo)
  try await engine.perform(.remove, password: nil, resources: .defaults)
  #expect(sudo.calls.isEmpty)
  try folder.install(helper: Data("installed".utf8))
  #expect(await engine.isInstalled())
  try await engine.perform(.remove, password: nil, resources: .defaults)
  #expect(sudo.calls.map(\.arguments)
    == [["/usr/bin/python3", "-I", folder.helper.path, "--instance", "test", "uninstall", "--user", NSUserName()]])
}

/// Removing the server over SSH first removes this account's engine, by the
/// development instance's own name, without ever asking for a password.
@Test func removingAServerRemovesItsEngineWhereSudoNeedsNoPassword() throws {
  let script = LinuxInstall.engineRemoval(instance: "check")
  #expect(script.contains(#"sudo -n "$python" -I /usr/local/lib/woven-bots-engine-check/bots-engine --instance check uninstall --user "$(id -un)" </dev/null"#))
  #expect(LinuxInstall.engineRemoval(instance: nil).contains("-I /usr/local/lib/woven-bots-engine/bots-engine uninstall"))
}
