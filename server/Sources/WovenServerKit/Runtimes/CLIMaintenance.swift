import Foundation
import Synchronization
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import WovenProtocol
import WovenServerCore

/// Installs, checks and updates the harness CLIs, which are the person's own.
/// Nothing here runs unless the person asked, except reading versions. Tests
/// give stand-ins for the machine's parts.
struct CLIMaintenance: Sendable {
  typealias Run = @Sendable (_ executable: String, _ arguments: [String], _ environment: [String: String],
                             _ timeout: Duration) async -> (status: Int32, output: String)

  var home = FileManager.default.homeDirectoryForCurrentUser.path
  var environment = ProcessInfo.processInfo.environment
  /// The CLI sessions run: a command's absolute path.
  var find: @Sendable (String) -> String? = { ChildProcess.find($0) }
  var updates = CLIUpdates.shared
  var run: Run = { executable, arguments, environment, timeout in
    let result = await ChildProcess.run(executable, arguments, environment: environment, timeout: timeout)
    return (result.status, result.output)
  }
  /// The body of a successful GET.
  var fetch: @Sendable (URL) async -> Data? = { url in
    let request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
    guard let (data, response) = try? await URLSession.shared.data(for: request),
          (response as? HTTPURLResponse)?.statusCode == 200 else { return nil }
    return data
  }
  var programs: @Sendable () async -> [RunningProgram]? = { await RunningProgram.all() }
  /// How long a program that is ending, or a start that had already passed
  /// the mark, is given before the CLI counts as in use.
  var patience: Duration = .seconds(5)

  /// The same machine, finding CLIs with `find`.
  func finding(_ find: @escaping @Sendable (String) -> String?) -> CLIMaintenance {
    var other = self
    other.find = find
    return other
  }

  private func command(_ harness: Harness) -> String { harness.cliCommand ?? harness.command }

  private func installation(_ harness: Harness, at path: String) -> CLIInstallation {
    CLIInstallation.read(harness, at: path, home: home, environment: environment)
  }

  /// Waits while `harness`'s CLI is being changed on this machine.
  func ready(_ harness: Harness) async throws { try await updates.ready(command(harness)) }

  // MARK: Status

  /// Adds whose installation the CLI at `path` is and whether it has what Woven runs it through.
  func describe(_ status: inout RuntimeStatus, _ harness: Harness, at path: String) async {
    status.installation = installation(harness, at: path).report
    if status.version != nil { status.incompatible = await missing(harness, at: path) }
  }

  /// What its help says it lacks, asked once for each release installed.
  private static let asked = Mutex<[String: (files: RuntimeFiles, missing: String?)]>([:])

  /// Why this CLI cannot serve Woven Matter, from its own help. Nil when it
  /// can, or gave no answer, which proves nothing.
  private func missing(_ harness: Harness, at path: String) async -> String? {
    guard let needs = harness.needs else { return nil }
    let files = RuntimeFiles([path])
    if let known = Self.asked.withLock({ $0[path] }), known.files == files { return known.missing }
    let help = await run(path, needs.arguments, [:], .seconds(20))
    guard help.status >= 0, !help.output.isEmpty else { return nil }
    let missing = help.output.contains(needs.shows) ? nil
      : "This \(harness.displayName) has no \(needs.name), which Woven Matter runs it through. Update \(harness.displayName)."
    Self.asked.withLock { $0[path] = (files, missing) }
    return missing
  }

  private func version(_ path: String) async -> String? {
    let result = await run(path, ["--version"], [:], .seconds(20))
    return result.status == 0 ? versionNumber(result.output) : nil
  }

  // MARK: The newest release

  /// The newest release an update of this machine's installation would bring:
  /// the one published where its owner gets it, on the channel it follows.
  /// Nil when either is not known for certain.
  func newestRelease(_ harness: Harness) async -> String? {
    guard let path = find(command(harness)) else { return nil }
    return await newestRelease(harness, installation(harness, at: path), installed: await version(path))
  }

  func newestRelease(_ harness: Harness, _ installation: CLIInstallation, installed: String?) async -> String? {
    guard let installed else { return nil }
    let prerelease = installed.contains("-")
    let kind = RuntimeKind(rawValue: harness.runtime)
    switch installation.owner {
    case .unknown: return nil
    case .homebrew(_, let name, let cask, let tap):
      // Its page is Homebrew's own taps only, and says nothing of a CLI that replaced itself since.
      guard installation.homebrewVersion == installed, tap == (cask ? "homebrew/cask" : "homebrew/core") else { return nil }
      let page = await json("https://formulae.brew.sh/api/\(cask ? "cask" : "formula")/\(name).json")
      let version = cask ? page?["version"]?.string : page?["versions"]?["stable"]?.string
      return Self.release(version.map { String($0.prefix { $0 != "," }) })
    case .npm(_, let package):
      // npm keeps no record of the tag something was installed with.
      guard !prerelease, let channel = kind == .claudeCode
        ? CLIInstallation.claudeChannel(home: home, environment: environment) : "latest" else { return nil }
      return Self.release(await json("https://registry.npmjs.org/\(package)/\(channel)")?["version"]?.string)
    case .vendor:
      switch kind {
      case .codex:
        // The updater follows `latest`, whatever prerelease was installed by hand.
        guard !prerelease, let tag = await json("https://releases.openai.com/codex/channels/latest")?["tag_name"]?.string,
              tag.hasPrefix("rust-v") else { return nil }
        return Self.release(String(tag.dropFirst(6)))
      case .claudeCode:
        guard let channel = CLIInstallation.claudeChannel(home: home, environment: environment) else { return nil }
        return Self.release(await text("https://downloads.claude.ai/claude-code-releases/\(channel)"))
      case .grokBuild:
        let channel = CLIInstallation.grokSetting("channel", home: home) ?? "stable"
        guard ["stable", "alpha", "enterprise"].contains(channel) else { return nil }
        return Self.release(await text("https://x.ai/cli/\(channel)"))
      case .openCode:
        guard !prerelease else { return nil }
        return Self.release(await json("https://opencode.ai/update/api/latest/cli/npm")?["version"]?.string)
      default: return nil
      }
    }
  }

  private func json(_ address: String) async -> JSONValue? {
    guard let url = URL(string: address), let data = await fetch(url) else { return nil }
    return try? JSONDecoder().decode(JSONValue.self, from: data)
  }

  private func text(_ address: String) async -> String? {
    guard let url = URL(string: address), let data = await fetch(url) else { return nil }
    return String(decoding: data.prefix(200), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
  }

  /// `text` when it is a version number and nothing else: an error page is no release.
  private static func release(_ text: String?) -> String? {
    text.flatMap { $0.wholeMatch(of: /[0-9]+(\.[0-9]+)+(-[0-9A-Za-z.-]+)?/) != nil ? $0 : nil }
  }

  // MARK: Installing and updating

  /// What `InstallRuntime` asks of a harness that is its CLI alone.
  func change(_ harness: Harness, _ request: RuntimeInstall) async throws {
    if request.intent == .update || (request.intent == nil && find(command(harness)) != nil) {
      try await update(harness, request)
    } else {
      try await install(harness)
    }
  }

  /// Installs a missing CLI with its vendor's installer. One that is there by now is left alone.
  func install(_ harness: Harness) async throws {
    let name = harness.displayName, command = command(harness)
    guard find(command) == nil else { return }
    guard let installer = harness.install?.command else { throw RuntimeError.failed("\(name) has no installer in the harness catalog.") }
    let hold = try updates.begin(command, name: name)
    defer { hold.end() }
    guard find(command) == nil else { return }
    let result = await run("/bin/sh", ["-c", installer], ["CODEX_NON_INTERACTIVE": "1"], .seconds(600))
    guard result.status == 0 else { throw RuntimeError.failed("\(installer) failed: \(Self.tail(result.output))") }
    guard let path = find(command) else {
      throw RuntimeError.failed("\(name)'s installer finished, but this machine still has no \(command) command where Woven Matter looks.")
    }
    guard await version(path) != nil else { throw RuntimeError.failed("\(name) was installed at \(path), but it does not run there.") }
  }

  /// Updates the CLI this machine's sessions run with what owns it, and only
  /// that one. While it is replaced nothing new starts it, and nothing that
  /// runs it is interrupted: with work under way the update is refused.
  func update(_ harness: Harness, _ request: RuntimeInstall) async throws {
    let name = harness.displayName, command = command(harness)
    guard find(command) != nil else {
      throw ProtocolError(.failed, "\(name) is not installed on this machine any more. Install it first.")
    }
    let hold = try updates.begin(command, name: name)
    defer { hold.end() }

    // Everything is read under the hold: what the page showed may be old.
    guard let path = find(command) else { throw RuntimeError.failed("\(name) is not installed on this machine.") }
    if let shown = request.installation, shown != path {
      throw ProtocolError(.failed, "This machine now runs the \(name) at \(path), not \(shown). Check for updates again first.")
    }
    let before = installation(harness, at: path)
    guard let updater = before.updater, let root = before.root else {
      throw ProtocolError(.failed, before.guidance ?? "Woven Matter can't update this \(name).")
    }
    let working = await request.release()
    guard working == 0 else {
      throw ProtocolError(.busy, "\(name) is at work in \(working == 1 ? "a chat" : "\(working) chats") on this machine. Update it once \(working == 1 ? "that is" : "they are") done.")
    }
    try await unused(before, root: root, name: name)

    let installed = await version(path)
    let newest = await newestRelease(harness, before, installed: installed)
    // Homebrew stays on its own cask or formula; the other updaters would leave a prerelease for the released line.
    if let installed, installed.contains("-"), newest == nil, before.homebrewVersion == nil {
      throw ProtocolError(.failed, "\(name) \(installed) is a prerelease, and Woven Matter can't tell which channel it follows, so it was left as it is. Update it the way you installed it.")
    }
    let result = await run(updater.executable, updater.arguments, updater.environment, .seconds(600))

    // What is there now is read again, however the updater ended.
    let now = find(command)
    let after = now.map { installation(harness, at: $0) }
    var updated: String?
    if let now { updated = await version(now) }
    guard result.status == 0 else {
      let state = updated.map { "\(name) is on \($0)." } ?? "\(name) does not run now. Install it again the way you installed it."
      let reason = result.status == -1 ? "did not finish" : "failed"
      throw RuntimeError.failed("\(updater.shown) \(reason). \(state)\n\(Self.tail(result.output))")
    }
    guard let now, let after, let updated else {
      throw RuntimeError.failed("\(updater.shown) finished, but \(name) does not run now. Install it again the way you installed it.")
    }
    guard now == path, after.owner.sameInstallation(as: before.owner) else {
      throw RuntimeError.failed("\(updater.shown) finished, but this machine now runs another \(name), at \(now). Remove the one you don't use.")
    }
    if let missing = await missing(harness, at: now) { throw RuntimeError.failed(missing) }
    if updated == installed, let newest, RuntimeStatus.isNewer(newest, than: updated) {
      throw RuntimeError.failed("\(updater.shown) finished without changing anything: \(name) is still on \(updated), and \(newest) is out.\n\(Self.tail(result.output))")
    }
  }

  /// Returns once nothing that this update would disturb runs the CLI.
  /// Sessions of its harness have been let go. What is left is Pi Durable's
  /// or channels' requests to Claude Code, a sign-in, an agent's own call, or
  /// another program of the person's.
  private func unused(_ installation: CLIInstallation, root: String, name: String) async throws {
    // A start that looked before the mark was there has become a program by the second look.
    let clock = ContinuousClock(), deadline = clock.now + patience
    var clear = 0
    while true {
      guard let list = await programs() else {
        throw RuntimeError.failed("Woven Matter could not see whether \(name) is in use, so it was left as it is.")
      }
      let using = RunningProgram.using(root, in: list)
      // The vendors' installers leave the files of what runs in place.
      let others = installation.keepsRunningFiles ? [] : using.others
      clear = using.ours.isEmpty && others.isEmpty ? clear + 1 : 0
      if clear == 2 { return }
      if clear == 0, clock.now >= deadline {
        if using.ours.isEmpty, let other = others.first {
          throw ProtocolError(.busy, "\(name) is also running outside Woven Matter (process \(other.pid)), from the files an update replaces. Quit it there, then update.")
        }
        throw ProtocolError(.busy, "\(name) is in use by Woven Matter on this machine: Pi Durable, channels, a sign-in or another agent is running it. Update it once that is done.")
      }
      try await Task.sleep(for: min(patience / 10, .milliseconds(500)))
    }
  }

  private static func tail(_ output: String) -> String {
    String(output.trimmingCharacters(in: .whitespacesAndNewlines).suffix(2000))
  }
}

extension CLIInstallation.Owner {
  /// The same owner in the same place.
  fileprivate func sameInstallation(as other: Self) -> Bool {
    switch (self, other) {
    case (.homebrew(let prefix, let name, let cask, _), .homebrew(let otherPrefix, let otherName, let otherCask, _)):
      prefix == otherPrefix && name == otherName && cask == otherCask
    default: self == other
    }
  }
}
