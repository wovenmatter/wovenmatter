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
                             _ timeout: Duration) async -> (status: Int32, output: String, errors: String)
  /// Runs an installer or updater to its end, with all it started, and returns all it wrote.
  typealias Change = @Sendable (_ hold: CLIUpdates.Hold, _ executable: String, _ arguments: [String], _ environment: [String: String],
                                _ timeout: Duration) async -> (status: Int32, output: String)

  var home = FileManager.default.homeDirectoryForCurrentUser.path
  var environment = ProcessInfo.processInfo.environment
  /// The CLI sessions run: a command's absolute path.
  var find: @Sendable (String) -> String? = { ChildProcess.find($0) }
  var updates = CLIUpdates.shared
  var run: Run = { executable, arguments, environment, timeout in
    await ChildProcess.run(executable, arguments, environment: environment, mergeErrors: false, leads: true, timeout: timeout)
  }
  var change: Change = { hold, executable, arguments, environment, timeout in
    await hold.run(executable, arguments, environment: environment, timeout: timeout)
  }
  /// The body of a successful GET.
  var fetch: @Sendable (URL) async -> Data? = { url in
    let request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
    guard let (data, response) = try? await URLSession.shared.data(for: request),
          (response as? HTTPURLResponse)?.statusCode == 200 else { return nil }
    return data
  }
  var programs: @Sendable () -> [RunningProgram]? = { RunningProgram.all() }
  /// How long what is ending is given before the CLI counts as in use.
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

  /// A use of `harness`'s CLI, for whatever is about to find and start it, once it is not being changed.
  func use(_ harness: Harness) async throws -> CLIUpdates.Use { try await updates.use(command(harness)) }

  /// What is known of a CLI that could not be asked, as it was being changed for longer than the caller waits.
  static func beingChanged(_ kind: RuntimeKind, _ name: String) -> RuntimeStatus {
    var status = RuntimeStatus(runtime: kind, name: name, installed: false, detail: "It is being installed or updated.")
    status.statusTimedOut = true
    return status
  }

  // MARK: Status

  /// Adds whose installation the CLI at `path`, which the caller uses, is and whether it has what Woven runs it through.
  func describe(_ status: inout RuntimeStatus, _ harness: Harness, at path: String) async {
    status.installation = installation(harness, at: path).report
    if status.version != nil { status.incompatible = await missing(harness, at: path) }
  }

  /// What its help says it lacks, asked once for each release installed.
  private static let asked = Mutex<[String: (files: RuntimeFiles, missing: String?)]>([:])

  /// Why this CLI cannot serve Woven Matter, from its own words: help that
  /// does not list what is needed, or an error that says it does not know it.
  /// Nil when it can. Any other failure proves nothing, and is asked again.
  private func missing(_ harness: Harness, at path: String) async -> String? {
    guard let needs = harness.needs else { return nil }
    let files = RuntimeFiles([path])
    if let known = Self.asked.withLock({ $0[path] }), known.files == files { return known.missing }
    let help = await run(path, needs.arguments, [:], .seconds(20))
    let text = help.output + "\n" + help.errors, has = help.status == 0 && text.contains(needs.shows)
    guard has || Self.lacks(needs, help.status, text) else { return nil }
    let missing = has ? nil
      : "This \(harness.displayName) has no \(needs.name), which Woven Matter runs it through. Update \(harness.displayName)."
    Self.asked.withLock { $0[path] = (files, missing) }
    return missing
  }

  private static func lacks(_ needs: Harness.Needs, _ status: Int32, _ output: String) -> Bool {
    if status == 0 { return output.range(of: #"\busage\b"#, options: [.regularExpression, .caseInsensitive]) != nil }
    let words = needs.arguments.filter { $0 != "--help" } + [needs.shows]
    return output.split(separator: "\n").contains { line in
      line.range(of: #"\b(unknown|unrecogni[sz]ed|unexpected|invalid|no such)\b.*\b(command|subcommand|option|argument|flag)s?\b"#,
                 options: [.regularExpression, .caseInsensitive]) != nil && words.contains { line.contains($0) }
    }
  }

  private func version(_ harness: Harness, _ path: String) async -> String? {
    let result = await run(path, ["--version"], [:], .seconds(20))
    return result.status == 0 ? versionNumber(result.output, of: harness) : nil
  }

  // MARK: The newest release

  /// The newest release an update of this machine's installation would bring,
  /// and which installation that is.
  func newestRelease(_ harness: Harness) async -> NewestRelease? {
    guard let use = try? await use(harness) else { return nil }
    defer { use.end() }
    guard let path = find(command(harness)) else { return nil }
    let installation = installation(harness, at: path)
    return await newestRelease(harness, installation, installed: await version(harness, path))
      .map { NewestRelease(version: $0, installation: installation.report.identity) }
  }

  /// The one published where its owner gets it, on the channel it follows.
  /// Nil when either is not known for certain.
  func newestRelease(_ harness: Harness, _ installation: CLIInstallation, installed: String?) async -> String? {
    guard let installed, let channel = installation.channel else { return nil }
    let prerelease = installed.contains("-")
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
      guard !prerelease else { return nil }
      return Self.release(await json("https://registry.npmjs.org/\(package)/\(channel)")?["version"]?.string)
    case .vendor:
      switch RuntimeKind(rawValue: harness.runtime) {
      case .codex:
        // The updater follows `latest`, whatever prerelease was installed by hand.
        guard !prerelease, let tag = await json("https://releases.openai.com/codex/channels/latest")?["tag_name"]?.string,
              tag.hasPrefix("rust-v") else { return nil }
        return Self.release(String(tag.dropFirst(6)))
      case .claudeCode:
        return Self.release(await text("https://downloads.claude.ai/claude-code-releases/\(channel)"))
      case .grokBuild:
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

  /// What `InstallRuntime` asks. Only a request that says so updates: one
  /// that does not say may be a page's, out of date, that meant to install.
  func carryOut(_ harness: Harness, _ request: RuntimeInstall) async throws {
    if request.intent == .update { try await update(harness, request) } else { try await install(harness) }
  }

  /// Installs a missing CLI with its vendor's installer. One that is there by now is left alone.
  func install(_ harness: Harness) async throws {
    let name = harness.displayName, command = command(harness)
    guard find(command) == nil else { return }
    guard let installer = harness.install?.command else { throw RuntimeError.failed("\(name) has no installer in the harness catalog.") }
    let hold = try updates.begin(command, name: name)
    defer { hold.end() }
    guard find(command) == nil else { return }
    let result = await change(hold, "/bin/sh", ["-c", installer], ["CODEX_NON_INTERACTIVE": "1"], .seconds(600))
    guard result.status == 0 else { throw RuntimeError.failed("\(installer) failed: \(Self.tail(result.output))") }
    guard let path = find(command) else {
      throw RuntimeError.failed("\(name)'s installer finished, but this machine still has no \(command) command where Woven Matter looks.")
    }
    guard await version(harness, path) != nil else {
      throw RuntimeError.failed("\(name) was installed at \(path), but it does not run there, or gives no version Woven Matter knows.")
    }
  }

  /// Updates the CLI this machine's sessions run with what owns it, and only
  /// that one, to a release known beforehand. While it is replaced nothing
  /// new starts it, and nothing that runs it is interrupted: with work under
  /// way the update is refused. Without a newer release it does nothing.
  func update(_ harness: Harness, _ request: RuntimeInstall) async throws {
    let name = harness.displayName, command = command(harness)
    guard find(command) != nil else {
      throw ProtocolError(.failed, "\(name) is not installed on this machine any more. Install it first.")
    }
    let hold = try updates.begin(command, name: name)
    defer { hold.end() }

    // Everything is read under the hold: what the page showed may be old.
    guard let path = find(command) else { throw RuntimeError.failed("\(name) is not installed on this machine.") }
    let before = installation(harness, at: path)
    guard let shown = request.installation, shown == before.report.identity else {
      throw ProtocolError(.failed, "The \(name) this machine runs, at \(path), is not the one the update was for. Check for updates again first.")
    }
    guard let updater = before.updater, let root = before.root else {
      throw ProtocolError(.failed, before.guidance ?? "Woven Matter can't update this \(name).")
    }
    guard let installed = await version(harness, path) else {
      throw RuntimeError.failed("The \(name) at \(path) does not run, or gives no version Woven Matter knows, so it was left as it is. Update it, or install it again, the way you installed it.")
    }
    guard let newest = await newestRelease(harness, before, installed: installed) else {
      throw ProtocolError(.failed, "Woven Matter can't tell which release comes after \(name) \(installed) here, so it was left as it is. To update it yourself, run: \(updater.shown)")
    }
    guard RuntimeStatus.isNewer(newest, than: installed) else { return }
    let working = await request.release()
    guard working == 0 else {
      throw ProtocolError(.busy, "\(name) is at work in \(working == 1 ? "a chat" : "\(working) chats") on this machine. Update it once \(working == 1 ? "that is" : "they are") done.")
    }
    try await unused(before, root: root, command: command, name: name, by: updater)
    // A terminal or another program can have changed it meanwhile.
    guard find(command) == path, installation(harness, at: path) == before else {
      throw ProtocolError(.failed, "\(name) changed on this machine as its update began, so it was left as it is. Check for updates again first.")
    }
    let result = await change(hold, updater.executable, updater.arguments, updater.environment, .seconds(600))

    // What is there now is read again, however the updater ended.
    let now = find(command)
    let after = now.map { installation(harness, at: $0) }
    var updated: String?
    if let now { updated = await version(harness, now) }
    guard result.status == 0 else {
      let state = updated.map { "\(name) is on \($0)." } ?? "\(name) does not run now, or gives no version Woven Matter knows. Install it again the way you installed it."
      let reason = result.status == -1 ? "did not finish" : "failed"
      throw RuntimeError.failed("\(updater.shown) \(reason). \(state)\n\(Self.tail(result.output))")
    }
    guard let now, let after, let updated else {
      throw RuntimeError.failed("\(updater.shown) finished, but \(name) does not run now, or gives no version Woven Matter knows. Install it again the way you installed it.")
    }
    guard now == path, after.report.identity == shown else {
      throw RuntimeError.failed("\(updater.shown) finished, but this machine now runs another \(name), at \(now). Remove the one you don't use.")
    }
    guard !RuntimeStatus.isNewer(installed, than: updated) else {
      throw RuntimeError.failed("\(updater.shown) finished, but \(name) went back from \(installed) to \(updated). The newest release is \(newest).\n\(Self.tail(result.output))")
    }
    guard !RuntimeStatus.isNewer(newest, than: updated) else {
      let state = updated == installed ? "without changing anything: \(name) is still on \(updated)" : "but \(name) is only on \(updated)"
      throw RuntimeError.failed("\(updater.shown) finished \(state), and \(newest) is out.\n\(Self.tail(result.output))")
    }
    if let missing = await missing(harness, at: now) { throw RuntimeError.failed(missing) }
  }

  /// Returns once nothing uses the CLI. No start of Woven Matter's can begin
  /// any more, and those that had are in `CLIUpdates.users`: every server's
  /// chats, checks and sign-ins, Pi Durable's and channels' requests. A
  /// terminal, an agent's own call or an earlier release's server leaves
  /// nothing there, so the running programs are read too.
  private func unused(_ installation: CLIInstallation, root: String, command: String, name: String,
                      by updater: CLIInstallation.Updater) async throws {
    let clock = ContinuousClock(), deadline = clock.now + patience
    while true {
      guard let busy = try inUse(installation, root: root, command: command, name: name, by: updater) else { return }
      guard clock.now < deadline else { throw ProtocolError(.busy, busy) }
      try await Task.sleep(for: min(patience / 10, .milliseconds(500)))
    }
  }

  /// What uses the CLI now, for people.
  private func inUse(_ installation: CLIInstallation, root: String, command: String, name: String,
                     by updater: CLIInstallation.Updater) throws -> String? {
    let unseen = RuntimeError.failed("Woven Matter could not see whether \(name) is in use, so it was left as it is.")
    guard let users = updates.users(command) else { throw unseen }
    if let user = users.first {
      return "\(name) is in use by Woven Matter on this machine (process \(user)): a chat, Pi Durable, channels, a check or a sign-in. Update it once that is done."
    }
    if installation.keepsRunningFiles { return nil }
    guard let programs = programs() else { throw unseen }
    // Only a CLI that Node or a shell runs can be what a program of another name hides.
    let isScript = installation.isScript
    var unsure: RunningProgram?
    for program in programs {
      switch program.runs(from: root) {
      case true?: return "\(name) is running on this machine (process \(program.pid)) from the files an update replaces. Quit it there, then update."
      case false?: continue
      case nil: if isScript { unsure = unsure ?? program }
      }
    }
    return unsure.map {
      "Process \($0.pid) (\($0.name)) may be running \(name) from the files an update replaces, and Woven Matter can't tell. Quit it, then update. If it is something else, update \(name) yourself with: \(updater.shown)"
    }
  }

  private static func tail(_ output: String) -> String {
    String(output.trimmingCharacters(in: .whitespacesAndNewlines).suffix(2000))
  }
}
