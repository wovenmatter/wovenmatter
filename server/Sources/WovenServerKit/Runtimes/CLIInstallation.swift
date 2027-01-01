import Foundation
import WovenProtocol
import WovenServerCore
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

/// The person's installation of one harness CLI, and who owns it: read from
/// where the command's links lead and what its package manager recorded
/// there, never from a name alone. What cannot be proven is `unknown`, which
/// nothing here changes.
struct CLIInstallation: Equatable, Sendable {
  enum Owner: Equatable, Sendable {
    /// The vendor's own installer.
    case vendor
    /// `tap` is the one Homebrew recorded.
    case homebrew(prefix: String, name: String, cask: Bool, tap: String)
    case npm(prefix: String, package: String)
    case unknown
  }

  /// What updates it: this executable, never one found again by name.
  struct Updater: Equatable, Sendable {
    var executable: String
    var arguments: [String]
    var environment: [String: String] = [:]
    /// The command, for people.
    var shown: String
  }

  var owner: Owner
  /// The command sessions run, before any link is followed.
  var path: String
  /// The file it leads to.
  var target: String
  /// The folder an update changes; running programs in it are running this
  /// installation. Nil when its owner is unknown.
  var root: String?
  var updater: Updater?
  /// Why there is no updater, and what to do instead.
  var guidance: String?
  /// Where its new releases come from (`RuntimeInstallation.channel`).
  var channel: String?
  /// The same command elsewhere on the search path, leading to other files.
  var others: [String] = []
  /// An update leaves the files of whatever runs in place, whoever started
  /// it. Only Codex's installer is known to: it puts each release in a folder
  /// of its own and removes an old one only once nothing has it open.
  var keepsRunningFiles = false

  /// Node or a shell runs it, so what runs it is a program of another name. An npm package always may.
  var isScript: Bool {
    if case .npm = owner { return true }
    guard let file = FileHandle(forReadingAtPath: target) else { return true }
    defer { try? file.close() }
    return (try? file.read(upToCount: 2)) == Data("#!".utf8)
  }

  /// What the wire says of it.
  var report: RuntimeInstallation {
    let (owner, package): (RuntimeInstallation.Owner, String?) = switch self.owner {
    case .vendor: (.vendor, nil)
    case .homebrew(_, let name, _, _): (.homebrew, name)
    case .npm(_, let package): (.npm, package)
    case .unknown: (.unknown, nil)
    }
    return RuntimeInstallation(owner: owner, path: path, package: package, root: root, channel: channel, canUpdate: updater != nil,
                               command: updater?.shown, guidance: guidance, others: others)
  }

  /// Reads the installation of `harness`'s CLI found at `path`. `home` and
  /// `environment` are the person's, as the vendors' installers use them.
  static func read(_ harness: Harness, at path: String, home: String, environment: [String: String]) -> CLIInstallation {
    let name = harness.displayName, command = harness.cliCommand ?? harness.command
    let target = real(path) ?? path
    var found = CLIInstallation(owner: .unknown, path: path, target: target)
    var seen: Set<String> = [target]
    for folder in ChildProcess.searchPath(environment["PATH"]).split(separator: ":") {
      let other = "\(folder)/\(command)"
      if FileManager.default.isExecutableFile(atPath: other), let file = real(other), seen.insert(file).inserted {
        found.others.append(other)
      }
    }

    if isInHomebrew(target) {
      guard let brew = homebrew(harness, command, target) else {
        found.guidance = "The \(name) at \(path) is in Homebrew's folders, but Homebrew's own records there don't show that it installed it, so Woven Matter leaves it alone. Update it the way you installed it."
        return found
      }
      found.owner = .homebrew(prefix: brew.prefix, name: brew.name, cask: brew.cask, tap: brew.tap)
      found.root = brew.root
      found.channel = brew.tap
      let executable = brew.prefix + "/bin/brew"
      let named = ["homebrew/core", "homebrew/cask"].contains(brew.tap) ? brew.name : "\(brew.tap)/\(brew.name)"
      let arguments = ["upgrade", brew.cask ? "--cask" : "--formula", named]
      let shown = "brew " + arguments.joined(separator: " ")
      if !FileManager.default.isExecutableFile(atPath: executable) {
        found.guidance = "Homebrew installed this \(name), but its brew command is not at \(executable). Update it where Homebrew runs, with: \(shown)"
      } else if !writable(brew.root) {
        found.guidance = "Homebrew installed this \(name) for another user. Update it from that account, with: \(shown)"
      } else {
        found.updater = Updater(executable: executable, arguments: arguments, shown: shown)
      }
      return found
    }

    if let manager = otherManagers.first(where: { target.contains($0.folder) }) {
      found.guidance = "\(manager.name) manages this \(name), at \(path). Update it with \(manager.name)."
      return found
    }

    if let npm = npmPackage(target) {
      // Claude Code's own updater keeps an npm installation on the channel its settings name.
      let channel = harness.runtime == RuntimeKind.claudeCode.rawValue ? claudeChannel(home: home, environment: environment) : "latest"
      let wanted = "\(npm.package)@\(channel ?? "latest")"
      let shown = "npm install --global --prefix \(npm.prefix) \(wanted)"
      guard npm.package == harness.latestPackage else {
        found.guidance = "The npm package \(npm.package) installed this \(name), which is not the one Woven Matter knows. Update it with: \(shown)"
        return found
      }
      // The prefix's own command has to be this one, or `npm install --global` there would change another.
      guard real("\(npm.prefix)/bin/\(command)") == target else {
        found.guidance = "This \(name) is an npm package in \(npm.prefix), but not one npm installed globally there. Update it the way you installed it."
        return found
      }
      found.owner = .npm(prefix: npm.prefix, package: npm.package)
      found.channel = channel
      found.root = npm.root
      // The npm and Node in Woven's own folders are never run, not even for what someone installed there
      // with an earlier release's: the account's own npm on its own search path does it, or the person.
      let own = wovenFolders(home, environment), isEarlier = isIn(own, npm.prefix)
      let places = ((isEarlier ? "" : npm.prefix + "/bin:") + (isEarlier ? environment["PATH"] ?? "" : ChildProcess.searchPath(environment["PATH"])))
        .split(separator: ":").map(String.init).filter { !isIn(own, $0) }
      let tool = places.map { $0 + "/npm" }.first { file in
        // npm is a script, which can name the Node that runs it.
        FileManager.default.isExecutableFile(atPath: file) && !isIn(own, file) && interpreter(file).map { !isIn(own, $0) } != false
      }
      // Otherwise the first `node` on the search path runs it, which can be a link to one of Woven's.
      let search = places.filter { !isIn(own, $0 + "/node") }
      let folders = [(npm.root as NSString).deletingLastPathComponent, npm.prefix + "/bin"]
      if channel == nil {
        found.guidance = unclearChannel(name)
      } else if tool == nil {
        found.guidance = "npm installed this \(name), but Woven Matter found no npm to update it with. Install Node.js with npm, then run: \(shown)"
      } else if !folders.allSatisfy(writable) {
        found.guidance = "npm installed this \(name) for the whole machine, so updating it needs an administrator. Run: sudo \(shown)"
      } else if let tool {
        // The `node` beside npm first: a prefix can have a Node and no npm, and another npm may not run on that Node.
        let beside = (tool as NSString).deletingLastPathComponent, bins = (search.contains(beside) ? [beside] : []) + search
        found.updater = Updater(executable: tool, arguments: ["install", "--global", "--prefix", npm.prefix, wanted],
                                environment: ["PATH": bins.joined(separator: ":")], shown: shown)
      }
      return found
    }

    if let root = vendorRoot(harness, target: target, home: home, environment: environment) {
      let isGrok = harness.runtime == RuntimeKind.grokBuild.rawValue
      // `grok update` follows this record, not the file it runs from.
      if isGrok, let installer = grokSetting("installer", home: home, absent: "internal"), installer != "internal" {
        found.guidance = "This \(name) is x.ai's own, but its settings (~/.grok/config.toml) say \(installer) installed it, so its updater may change another one. Update it the way you installed it."
        return found
      }
      if isGrok, grokSetting("installer", home: home, absent: "internal") == nil {
        found.guidance = "Woven Matter can't read what installed this \(name) in its settings (~/.grok/config.toml), so it leaves it alone. Update it the way you installed it."
        return found
      }
      if isIn(wovenFolders(home, environment), (path as NSString).deletingLastPathComponent) {
        // Its updater could write where the link is, which the next release of Woven Matter replaces.
        found.guidance = "This \(name) at \(target) is found only through a link of Woven Matter's at \(path). Update it where it is, the way you installed it."
        return found
      }
      found.owner = .vendor
      found.root = root
      found.channel = switch RuntimeKind(rawValue: harness.runtime) {
      case .claudeCode: claudeChannel(home: home, environment: environment)
      case .grokBuild: grokSetting("channel", home: home, absent: "stable")
      default: "latest"
      }
      found.keepsRunningFiles = harness.runtime == RuntimeKind.codex.rawValue
      if found.channel == nil {
        found.guidance = unclearChannel(name)
        return found
      }
      guard let update = harness.update, let arguments = update.arguments else { return found }
      var environment: [String: String] = [:]
      if harness.runtime == RuntimeKind.codex.rawValue {
        environment["CODEX_NON_INTERACTIVE"] = "1"
        // Its updater runs the installer again, which makes its link in `~/.local/bin` unless told where the link is.
        let folder = (path as NSString).deletingLastPathComponent
        if real(folder).map({ !inside($0, root) }) == true { environment["CODEX_INSTALL_DIR"] = folder }
      }
      found.updater = Updater(executable: path, arguments: arguments, environment: environment, shown: update.command)
      return found
    }

    found.guidance = "Woven Matter can't tell what installed the \(name) at \(path), so it leaves it alone. Update it the way you installed it."
    return found
  }

  // MARK: Evidence

  /// Version managers and package managers Woven Matter does not run, by
  /// where they keep what they install.
  private static let otherManagers: [(folder: String, name: String)] = [
    ("/mise/installs/", "mise"), ("/.asdf/", "asdf"), ("/.volta/", "Volta"), ("/.bun/", "Bun"), ("/pnpm/", "pnpm"),
    ("/.pnpm/", "pnpm"), ("/.yarn/", "Yarn"), ("/yarn/global/", "Yarn"), ("/nix/store/", "Nix"), ("/snap/", "Snap"),
  ]

  /// The file `path` leads to, with every link in it followed.
  static func real(_ path: String) -> String? {
    guard let resolved = realpath(path, nil) else { return nil }
    defer { free(resolved) }
    return String(cString: resolved)
  }

  static func inside(_ path: String, _ folder: String) -> Bool { path.hasPrefix(folder + "/") }

  private static func writable(_ path: String) -> Bool { access(path, W_OK) == 0 }

  private static func isInHomebrew(_ target: String) -> Bool { target.contains("/Caskroom/") || target.contains("/Cellar/") }

  /// The cask or formula that installed `target`, in `<prefix>/Caskroom/<cask>/<version>/…`
  /// or `<prefix>/Cellar/<formula>/<version>/…`. Nil unless Homebrew's receipt
  /// there can be read, the package is one that is this CLI, and the package
  /// itself put the command that leads to `target` in place. A folder's name
  /// alone proves nothing: Homebrew's `grok`, say, is another program.
  private static func homebrew(_ harness: Harness, _ command: String, _ target: String)
    -> (prefix: String, name: String, cask: Bool, tap: String, root: String)? {
    for (folder, cask) in [("/Caskroom/", true), ("/Cellar/", false)] {
      guard let range = target.range(of: folder) else { continue }
      let parts = target[range.upperBound...].split(separator: "/").map(String.init)
      guard parts.count > 2, harness.homebrew?.contains(parts[0]) == true else { return nil }
      let prefix = String(target[..<range.lowerBound]), name = parts[0]
      let root = prefix + folder + name, release = root + "/" + parts[1]
      guard let receipt = json(cask ? root + "/.metadata/INSTALL_RECEIPT.json" : release + "/INSTALL_RECEIPT.json"),
            let tap = receipt["source"]?["tap"]?.string, !tap.isEmpty else { return nil }
      if cask {
        // The receipt names the release and each command the cask links.
        guard receipt["source"]?["version"]?.string == parts[1], real("\(prefix)/bin/\(command)") == target,
              (receipt["uninstall_artifacts"]?.array ?? []).contains(where: { links($0["binary"]?.array ?? [], command, to: target) })
        else { return nil }
      } else {
        // The keg's own command, in the release Homebrew has in use.
        guard real("\(release)/bin/\(command)") == target, real("\(prefix)/opt/\(name)") == release else { return nil }
      }
      return (prefix, name, cask, tap, root)
    }
    return nil
  }

  /// A cask's `binary` (`[file, {"target": name}]`) is `command`, leading to `target`.
  private static func links(_ binary: [JSONValue], _ command: String, to target: String) -> Bool {
    func last(_ path: String?) -> String? { path.map { ($0 as NSString).lastPathComponent } }
    guard let file = last(binary.first?.string) else { return false }
    return last(binary.dropFirst().first?["target"]?.string) ?? file == command && file == last(target)
  }

  /// The release folder's name, which is the version Homebrew installed.
  var homebrewVersion: String? {
    guard case .homebrew = owner, let root, Self.inside(target, root) else { return nil }
    let folder = target.dropFirst(root.count + 1).prefix { $0 != "/" }
    // A cask's build after a comma and a formula's revision are Homebrew's own.
    return String(folder.prefix { $0 != "," && $0 != "_" })
  }

  /// `<prefix>/lib/node_modules/<package>/…`, whose manifest names the package.
  private static func npmPackage(_ target: String) -> (prefix: String, package: String, root: String)? {
    guard let range = target.range(of: "/lib/node_modules/") else { return nil }
    let parts = target[range.upperBound...].split(separator: "/")
    guard let first = parts.first else { return nil }
    let package = parts.prefix(first.hasPrefix("@") ? 2 : 1).joined(separator: "/")
    let root = target[..<range.upperBound] + package
    guard json(root + "/package.json")?["name"]?.string == package else { return nil }
    return (String(target[..<range.lowerBound]), package, String(root))
  }

  /// Woven Matter's own folders on a Linux machine, one for each instance (`LinuxInstall`). A release in
  /// one has Node, and links to what someone installed with the npm of an earlier one.
  private static func wovenFolders(_ home: String, _ environment: [String: String]) -> [String] {
    let shared = home + "/.local/share"
    var folders = ((try? FileManager.default.contentsOfDirectory(atPath: shared)) ?? [])
      .filter { $0 == "woven-server" || $0.hasPrefix("woven-server-") }.map { shared + "/" + $0 }
    if let resources = environment["WOVEN_RESOURCES"], resources.hasSuffix("/release/resources") {
      folders.append(String(resources.dropLast("/release/resources".count)))
    }
    return folders.compactMap(real)
  }

  /// Whether `path` is in one of `folders` or leads there.
  private static func isIn(_ folders: [String], _ path: String) -> Bool {
    let file = real(path) ?? path
    return folders.contains { inside(file, $0) }
  }

  /// The program a script names in its first line, itself or as what `env` is to find: an absolute path, or nil.
  private static func interpreter(_ script: String) -> String? {
    guard let file = FileHandle(forReadingAtPath: script) else { return nil }
    defer { try? file.close() }
    let line = String(decoding: ((try? file.read(upToCount: 1024)) ?? Data()).prefix { $0 != 10 }, as: UTF8.self)
    guard line.hasPrefix("#!") else { return nil }
    return line.dropFirst(2).split(whereSeparator: \.isWhitespace).map(String.init)
      .first { $0.hasPrefix("/") && ($0 as NSString).lastPathComponent != "env" }
  }

  private static func unclearChannel(_ name: String) -> String {
    "Woven Matter can't tell which update channel this \(name)'s settings follow. Update it the way you installed it."
  }

  /// The folder each vendor's installer keeps its releases in, when `target` is in it.
  private static func vendorRoot(_ harness: Harness, target: String, home: String, environment: [String: String]) -> String? {
    func set(_ name: String) -> String? { environment[name].flatMap { $0.hasPrefix("/") ? $0 : nil } }
    let folders: [String] = switch RuntimeKind(rawValue: harness.runtime) {
    case .codex: [(set("CODEX_HOME") ?? home + "/.codex") + "/packages/standalone"]
    case .claudeCode: [(set("XDG_DATA_HOME") ?? home + "/.local/share") + "/claude", home + "/.local/share/claude"]
    case .grokBuild: [home + "/.grok/downloads", home + "/.grok/bin"]
    case .openCode: [home + "/.opencode/bin"]
    default: []
    }
    for folder in folders {
      if let root = real(folder), inside(target, root) { return root }
    }
    return nil
  }

  /// The channel Claude Code's updater follows: its settings'
  /// `autoUpdatesChannel`, else `latest`. Nil for one Woven does not know, and
  /// for settings that are there and can't be read.
  static func claudeChannel(home: String, environment: [String: String]) -> String? {
    let folder = environment["CLAUDE_CONFIG_DIR"].flatMap { $0.hasPrefix("/") ? $0 : nil } ?? home + "/.claude"
    let file = folder + "/settings.json"
    guard isThere(file) else { return "latest" }
    guard case .object(let settings)? = json(file) else { return nil }
    guard let channel = settings["autoUpdatesChannel"] else { return "latest" }
    return channel.string.flatMap { ["latest", "stable"].contains($0) ? $0 : nil }
  }

  /// A key of the `[cli]` table in Grok Build's settings, which its installer
  /// writes and its updater follows, or `absent` when they do not have it. Nil
  /// when that can't be told.
  static func grokSetting(_ key: String, home: String, absent: String) -> String? {
    let file = home + "/.grok/config.toml"
    guard isThere(file) else { return absent }
    guard let text = try? String(contentsOfFile: file, encoding: .utf8) else { return nil }
    return switch TOMLString.read(["cli", key], in: text) {
    case .absent: absent
    case .value(let value): value
    case .unclear: nil
    }
  }

  /// Only an answer that nothing is there counts as nothing: a file this user may not read is there.
  private static func isThere(_ path: String) -> Bool {
    var info = stat()
    return lstat(path, &info) == 0 || (errno != ENOENT && errno != ENOTDIR)
  }

  static func json(_ path: String) -> JSONValue? {
    (try? Data(contentsOf: URL(fileURLWithPath: path))).flatMap { try? JSONDecoder().decode(JSONValue.self, from: $0) }
  }
}
