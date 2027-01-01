import Foundation
import WovenProtocol
#if canImport(Glibc)
import Glibc
#endif

/// Installs, updates and uninstalls the Linux server on another machine over
/// SSH, with the person's own SSH setup. The server runs there as a systemd
/// user unit, `woven-server` (a development instance appends its name), with
/// everything under ~/.local/share/<unit>: the release (the static binary and
/// the resources its child processes need: Pi Durable, the channels runtime, the
/// harness catalog and the ACP adapters), Node, and the data folder, which an update keeps.
///
/// The release is put together at install from this Mac: the static
/// `woven-server` for the target's architecture, which the app carries in
/// `bundle` (`linux-<arch>/woven-server`), and this Mac's own copy of
/// the resources, without its Node and Chromium. The target downloads the
/// official Linux Node that `bundle/node.json` names from nodejs.org, and the
/// Chrome Headless Shell that `default-agent/browser-build.json` names from
/// Playwright's CDN, and checks each against the SHA-256 recorded there.
struct LinuxInstall: Sendable {
  struct Failure: Error, CustomStringConvertible {
    let description: String
  }

  var bundle: URL
  var instance: String?
  var port: Int
  var appVersion: String
  /// A development instance offers the stand-in runtime there too.
  var standIn: Bool
  /// Where Pi Durable, the channels runtime, the ACP adapters and the harness files come from.
  var resources: URL = Resources.root

  var unit: String { Self.unitName(instance: instance) }

  /// A machine reached over SSH: the host and user exactly as the person
  /// gave them at install, so their own SSH settings for that host apply
  /// unchanged, and, for a machine already installed there, its id. Every
  /// command on an installed machine first checks that the server there is
  /// that machine, so a host that now names another machine is never changed.
  struct Target: Sendable, Equatable {
    var host: String
    var user: String?
    var machineID: String?
  }

  /// The release this Mac carries for each architecture, from the app's resources.
  static var standardBundle: URL {
    if let path = ProcessInfo.processInfo.environment["WOVEN_LINUX_SERVER"] { return URL(fileURLWithPath: path, isDirectory: true) }
    return Resources.root.appendingPathComponent("linux-server", isDirectory: true)
  }

  /// Copies the release there and (re)starts the unit. The data folder stays.
  /// Returns the id of the machine the server there runs as. `progress` is
  /// told each stage as it begins, up to `starting`.
  @discardableResult
  func install(on target: Target, progress: @escaping @Sendable (InstallStage) -> Void = { _ in }) async throws -> String {
    let host = target.host
    progress(.checking)
    let facts = try await ssh(target, script: """
      uname -m
      command -v systemctl >/dev/null && echo systemd || echo none
      loginctl show-user "$(id -un)" -p Linger --value 2>/dev/null || echo unknown
      "${SHELL:-/bin/sh}" -lc 'printf %s "$PATH"' 2>/dev/null </dev/null || printf %s "$PATH"
      """).split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
    guard facts.count >= 4 else { throw Failure(description: "\(host) did not describe itself over SSH.") }
    let arch = facts[0].trimmingCharacters(in: .whitespaces)
    guard ["x86_64", "aarch64"].contains(arch) else { throw Failure(description: "\(host) is \(arch); the server runs on x86_64 and aarch64.") }
    guard facts[1] == "systemd" else { throw Failure(description: "\(host) has no systemd to run the server.") }
    let linger = facts[2].trimmingCharacters(in: .whitespaces)
    let reported = facts[3...].joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
    // It goes into the unit file, so only a plain one-line PATH is used.
    let path = reported.contains(where: { $0.isNewline || $0 == "%" || $0 == "\\" }) ? "" : reported

    // The Linux Node release and its SHA-256 for this architecture.
    guard let record = try? Data(contentsOf: bundle.appendingPathComponent("node.json")),
          let node = try? JSONDecoder().decode([String: String].self, from: record),
          let nodeVersion = node["version"], let nodeSHA256 = node[arch],
          !nodeVersion.isEmpty, Self.isPlain(nodeVersion, extra: "."), nodeSHA256.count == 64, Self.isPlain(nodeSHA256, extra: "") else {
      throw Failure(description: "This Mac does not carry the Linux server for \(arch).")
    }
    // The Chromium build and its SHA-256 for this architecture, from the record the app's build uses.
    let browserPlatform = arch == "x86_64" ? "linux64" : "linux-arm64"
    guard let browserRecord = try? Data(contentsOf: resources.appendingPathComponent("default-agent/browser-build.json")),
          let browser = try? JSONDecoder().decode(BrowserBuild.self, from: browserRecord),
          let browserSHA256 = browser.sha256[browserPlatform],
          !browser.version.isEmpty, Self.isPlain(browser.version, extra: "."),
          browserSHA256.count == 64, Self.isPlain(browserSHA256, extra: "") else {
      throw Failure(description: "This Mac does not carry the Chromium record for Linux on \(arch).")
    }
    let staging = FileManager.default.temporaryDirectory.appendingPathComponent("woven-install-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: staging) }
    progress(.packing)
    let upload = try await payload(arch: arch, in: staging)

    let root = "$HOME/.local/share/\(unit)"
    let nodeFolder = "node/v\(nodeVersion)"
    let nodeName = "node-v\(nodeVersion)-linux-\(arch == "x86_64" ? "x64" : "arm64")"
    var arguments = ["%h/.local/share/\(unit)/data", "--port", String(port), "--app-version", appVersion]
    // A development instance keeps its new folders with its data, not in ~/Woven Matter.
    if let instance { arguments += ["--instance", instance, "--folders", "%h/.local/share/\(unit)/folders"] }
    if standIn { arguments.append("--stand-in-runtime") }
    // How this Mac reached it, which the server keeps on its own row. Both
    // are plain (`sshArguments` refused them otherwise), so safe in the unit file.
    arguments += ["--ssh-host", host]
    if let user = target.user, !user.isEmpty { arguments += ["--ssh-user", user] }
    let resourcesFolder = "%h/.local/share/\(unit)/release/resources"
    let unitText = """
      [Unit]
      Description=Woven Matter server\(instance.map { " (\($0))" } ?? "")
      After=network-online.target

      [Service]
      ExecStart=%h/.local/share/\(unit)/release/woven-server \(arguments.joined(separator: " "))
      Environment=WOVEN_RESOURCES=\(resourcesFolder)
      Environment=WOVEN_NODE=%h/.local/share/\(unit)/\(nodeFolder)/bin/node
      Environment=PATH=\(Self.servicePath(login: path, unit: unit, nodeVersion: nodeVersion))
      StandardOutput=append:%h/.local/share/\(unit)/data/server.log
      StandardError=append:%h/.local/share/\(unit)/data/server.log
      Restart=on-failure
      RestartSec=5
      # Another machine removed this one: stay stopped.
      RestartPreventExitStatus=3

      [Install]
      WantedBy=default.target
      """
    progress(.sending)
    let installed = try await ssh(target, input: upload, onLine: { line in
      if let stage = Self.stage(marked: line) { progress(stage) }
    }, script: """
      set -eu
      root="\(root)"
      mkdir -p "$root/data" "$HOME/.config/systemd/user"
      rm -rf "$root/release.next"
      mkdir -p "$root/release.next/resources"
      tar -xzf - -C "$root/release.next/resources"
      mv "$root/release.next/resources/woven-server" "$root/release.next/woven-server"
      chmod 0755 "$root/release.next/woven-server"
      \(Self.nodeStep(version: nodeVersion, name: nodeName, sha256: nodeSHA256, browser: browser.version))
      \(Self.nodeFolders)
      \(Self.olderCommands)
      \(Self.chromiumStep(version: browser.version, platform: browserPlatform, sha256: browserSHA256))
      echo "\(Self.marker)starting"
      systemctl --user stop \(unit).service 2>/dev/null || true
      rm -rf "$root/release"
      mv "$root/release.next" "$root/release"
      \(Self.nodeCleanup)
      for other in "$root/browser"/*; do [ "$other" = "$browser" ] || rm -rf "$other"; done
      cat > "$HOME/.config/systemd/user/\(unit).service" <<'WOVEN_UNIT'
      \(unitText)
      WOVEN_UNIT
      systemctl --user daemon-reload
      systemctl --user enable \(unit).service >/dev/null 2>&1
      systemctl --user restart \(unit).service
      # The server names its machine once it has started.
      i=0
      while [ ! -s "$root/data/machine-id" ] && [ "$i" -lt 60 ]; do sleep 1; i=$((i + 1)); done
      cat "$root/data/machine-id"
      """)
    if linger == "no" {
      // Without lingering the unit stops when the person logs out there.
      _ = try? await ssh(target, script: "loginctl enable-linger \"$(id -un)\"")
    }
    let machineID = Self.machineID(installed)
    guard !machineID.isEmpty else { throw Failure(description: "The server on \(host) did not start.") }
    return machineID
  }

  /// The install script's Node step, with `$root` set. Unless that version is
  /// already there, it downloads the archive `name` from nodejs.org, checks it
  /// against `sha256` and keeps only Node itself: the archive's npm never
  /// reaches the machine. It sets `$node`, the version's folder.
  static func nodeStep(version: String, name: String, sha256: String, browser: String) -> String {
    """
    # Node from nodejs.org, checked against the SHA-256 this Mac carries.
    node="$root/node/v\(version)"
    if [ ! -x "$node/bin/node" ] || [ ! -x "$root/browser/\(browser)/chrome-headless-shell" ]; then
      echo "\(marker)node"
    fi
    if [ ! -x "$node/bin/node" ]; then
      rm -rf "${root:?}/node.next"
      mkdir -p "$root/node.next" "$root/node"
      url="https://nodejs.org/dist/v\(version)/\(name).tar.gz"
      \(download(to: "$root/node.next/node.tar.gz", what: "Node", from: "nodejs.org"))
      [ "$(sha256sum "$root/node.next/node.tar.gz" | cut -d ' ' -f 1)" = "\(sha256)" ] \\
        || { echo "The Node download from nodejs.org does not match its SHA-256." >&2; exit 1; }
      tar -xzf "$root/node.next/node.tar.gz" --strip-components=1 -C "$root/node.next" \\
        "\(name)/bin/node" "\(name)/LICENSE"
      # Node itself last: until it is there, this step runs again.
      mkdir -p "$node/bin"
      mv -f "$root/node.next/LICENSE" "$node/LICENSE"
      mv -f "$root/node.next/bin/node" "$node/bin/node"
      rm -rf "${root:?}/node.next"
    fi
    # Node must run here (a bare system can lack a library it needs) before the running server is replaced.
    "$node/bin/node" --version >/dev/null
    """
  }

  /// The service's search path: the account's own, the Node in use with any
  /// command someone installed there, then the links `olderCommands` makes.
  static func servicePath(login: String, unit: String, nodeVersion: String) -> String {
    let root = "%h/.local/share/\(unit)"
    return [login.isEmpty ? "/usr/local/bin:/usr/bin:/bin" : login, "\(root)/node/v\(nodeVersion)/bin", "\(root)/release/commands"]
      .joined(separator: ":")
  }

  /// What tells a folder this install unpacked Node into from anything else
  /// there: a real folder, never a link to one, named for a version, with Node in it.
  static let nodeFolders = #"""
    real() { for each in "$@"; do [ -d "$each" ] && [ ! -L "$each" ] || return 1; done; }
    node_folder() {
      case "${1##*/v}" in ""|*[!0-9.]*) return 1 ;; esac
      real "$root" "$root/node" "$1" "$1/bin" && [ -f "$1/bin/node" ] && [ ! -L "$1/bin/node" ]
    }
    """#

  /// A person or an agent may have installed commands with the npm earlier
  /// releases unpacked. The new release links those in the folders of other
  /// Node versions, the newest version's where two have one, so sessions still find
  /// them. They run on the Node in use; an older Node or npm is never linked.
  static let olderCommands = #"""
    mkdir -p "$root/release.next/commands"
    for name in $(ls "$root/node" | sort -V); do
      older="$root/node/$name"
      [ "$older" != "$node" ] && node_folder "$older" || continue
      for command in "$older/bin"/*; do
        case "${command##*/}" in node|npm|npx|corepack) continue ;; esac
        case "$(readlink "$command" || true)" in */node_modules/npm/*|*/node_modules/corepack/*) continue ;; esac
        [ -f "$command" ] && [ -x "$command" ] && [ ! "$command" -ef "$older/bin/node" ] || continue
        ln -sf "$command" "$root/release.next/commands/"
      done
    done
    """#

  /// Once the server has stopped, removes the npm earlier releases unpacked with
  /// Node, and other versions of Node that hold nothing else. It removes only
  /// what is as the archive had it: nothing in the archive's npm is newer than its
  /// LICENSE, so an npm someone updated or put a file in stays, like anything
  /// reached through a link. A failure here never keeps the server from starting.
  static let nodeCleanup = #"""
    clean_node() {
      for unpacked in "$root/node"/v*; do
        node_folder "$unpacked" && [ -f "$unpacked/LICENSE" ] && [ ! -L "$unpacked/LICENSE" ] || continue
        packages="$unpacked/lib/node_modules"
        for package in npm corepack; do
          real "$unpacked/lib" "$packages" "$packages/$package" || continue
          grep -q "^  \"name\": \"$package\"," "$packages/$package/package.json" || continue
          later="$(find "$packages/$package" -newer "$unpacked/LICENSE" 2>&1)" && [ -z "$later" ] || continue
          for tool in npm npx corepack; do
            case "$(readlink "$unpacked/bin/$tool")" in
              "../lib/node_modules/$package/"*) rm -f "$unpacked/bin/$tool" ;;
            esac
          done
          rm -rf "${packages:?}/$package"
        done
        if real "$unpacked/lib" "$packages"; then rmdir "$packages" && rmdir "$unpacked/lib"; fi
        [ "$unpacked" != "$node" ] || continue
        [ "$(find "$unpacked" | LC_ALL=C sort)" = "$(printf '%s\n' "$unpacked" "$unpacked/LICENSE" "$unpacked/bin" "$unpacked/bin/node")" ] || continue
        rm -f "$unpacked/bin/node" "$unpacked/LICENSE"
        rmdir "$unpacked/bin" "$unpacked"
      done
    }
    clean_node >/dev/null 2>&1 || true
    """#

  /// Downloads `$url` to `file` with curl or wget, retrying, and stops the
  /// install with its own message when that fails or the transfer stalls, well
  /// within the SSH command's time limit.
  static func download(to file: String, what: String, from host: String) -> String {
    """
    if command -v curl >/dev/null 2>&1; then
      download() { curl -fsSL --retry 3 --connect-timeout 20 --speed-limit 10000 --speed-time 60 -o "\(file)" "$url"; }
    elif command -v wget >/dev/null 2>&1; then
      download() { wget -q --timeout=60 --tries=3 -O "\(file)" "$url"; }
    else echo "Downloading \(what) needs curl or wget." >&2; exit 1
    fi
    download || { echo "\(what) could not be downloaded from \(host)." >&2; exit 1; }
    """
  }

  /// The Chromium version and each platform's archive SHA-256, as `default-agent/browser-build.json` records them.
  struct BrowserBuild: Decodable {
    var version: String
    var sha256: [String: String]
  }

  /// The install script's Chromium step, after Node is ready and the release is
  /// unpacked in `$root/release.next`, with `$root` and `$node` set. Unless that
  /// version is already there, it downloads the Chrome Headless Shell archive
  /// from Playwright's CDN, checks it against `sha256`, and unpacks it with
  /// Node and the release's own Playwright, so the machine needs no unzip.
  /// It sets `$browser`, the version's folder, and links the release's
  /// `default-agent/bin/browser` to it. `version` and `sha256` must be plain.
  static func chromiumStep(version: String, platform: String, sha256: String) -> String {
    let name = "chrome-headless-shell-\(platform)"
    return """
      # Chromium from Playwright's CDN, checked against the SHA-256 this Mac carries.
      browser="$root/browser/\(version)"
      if [ ! -x "$browser/chrome-headless-shell" ]; then
        rm -rf "$root/browser.next"
        mkdir -p "$root/browser.next" "$root/browser"
        url="https://cdn.playwright.dev/builds/cft/\(version)/\(platform)/\(name).zip"
        \(download(to: "$root/browser.next/browser.zip", what: "Chromium", from: "cdn.playwright.dev"))
        [ "$(sha256sum "$root/browser.next/browser.zip" | cut -d ' ' -f 1)" = "\(sha256)" ] \\
          || { echo "The Chromium download from cdn.playwright.dev does not match its SHA-256." >&2; exit 1; }
        "$node/bin/node" -e 'require(process.argv[1]).utils.extractZip(process.argv[2], { dir: process.argv[3] })' \\
          "$root/release.next/resources/default-agent/node_modules/playwright-core/lib/coreBundle.js" \\
          "$root/browser.next/browser.zip" "$root/browser.next" \\
          || { echo "The Chromium download could not be unpacked." >&2; exit 1; }
        [ -x "$root/browser.next/\(name)/chrome-headless-shell" ] \\
          || { echo "The Chromium download has no chrome-headless-shell." >&2; exit 1; }
        rm -rf "$browser"
        mv "$root/browser.next/\(name)" "$browser"
        rm -rf "$root/browser.next"
      fi
      mkdir -p "$root/release.next/resources/default-agent/bin"
      ln -s "$browser" "$root/release.next/resources/default-agent/bin/browser"
      """
  }

  /// What the install script prints before each stage it reaches.
  static let marker = "woven-install-stage: "

  static func stage(marked line: String) -> InstallStage? {
    line.hasPrefix(marker) ? InstallStage(rawValue: String(line.dropFirst(marker.count))) : nil
  }

  /// The machine id the install script ends with, after its stage lines.
  static func machineID(_ output: String) -> String {
    output.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
      .last { !$0.isEmpty && !$0.hasPrefix(marker) } ?? ""
  }

  /// One gzip tar for SSH's standard input, unpacked there into the release's
  /// resources: `woven-server` for `arch` and, from `resources`, Pi Durable
  /// without this Mac's Node and Chromium or the npm a stale build can hold, the channels runtime, the ACP adapters and the
  /// harness files. No build of Claude Code or Codex and no tests, so a source checkout sends the same.
  func payload(arch: String, in staging: URL) async throws -> URL {
    let server = bundle.appendingPathComponent("linux-\(arch)", isDirectory: true)
    guard FileManager.default.fileExists(atPath: server.appendingPathComponent("woven-server").path) else {
      throw Failure(description: "This Mac does not carry the Linux server for \(arch).")
    }
    let upload = staging.appendingPathComponent("release.tar.gz")
    // `^` anchors at the top, so the packages' own lib, bin and test folders stay.
    let excluded = ["^default-agent/bin", "^default-agent/lib", "^default-agent/test", "^channels/test", "^adapters/test",
                    "@anthropic-ai/claude-agent-sdk-*-*", "@openai/codex-*-*", ".DS_Store"]
    let packed = await ChildProcess.run("/usr/bin/tar", ["-czf", upload.path, "--no-mac-metadata", "--no-xattrs"]
                                          + excluded.flatMap { ["--exclude", $0] }
                                          + ["-C", server.path, "woven-server", "-C", resources.path, "default-agent", "channels", "adapters", "harnesses"],
                                        timeout: .seconds(600))
    guard packed.status == 0 else { throw Failure(description: "Could not pack the Linux server: \(packed.output)") }
    return upload
  }

  /// Stops and disables the unit and deletes everything it had there, its
  /// socket directory under /tmp included.
  func uninstall(on target: Target) async throws {
    _ = try await ssh(target, script: Self.engineRemoval(instance: instance) + """
      systemctl --user disable --now \(unit).service >/dev/null 2>&1 || true
      sockets="$("$HOME/.local/share/\(unit)/release/woven-server" --socket-folder "$HOME/.local/share/\(unit)/data" 2>/dev/null)" || true
      case "$sockets" in "/tmp/woven-$(id -u)/"?*) rm -rf "$sockets" ;; esac
      rm -f "$HOME/.config/systemd/user/\(unit).service"
      systemctl --user daemon-reload || true
      systemctl --user reset-failed \(unit).service >/dev/null 2>&1 || true
      rm -rf "$HOME/.local/share/\(unit)"
      """)
  }

  /// The container engine earlier releases ran channels' tools in, as root, removed by its
  /// installed root-owned copy where sudo needs no password. It never asks, and a failure
  /// leaves the engine as it is.
  static func engineRemoval(instance: String?) -> String {
    let helper = "/usr/local/lib/woven-bots-engine\(instance.map { "-" + $0 } ?? "")/bots-engine"
    let options = instance.map { " --instance \($0)" } ?? ""
    let pythons = ["/usr/bin", "/bin", "/usr/local/bin", "/usr/sbin", "/sbin", "/usr/local/sbin"]
      .map { $0 + "/python3" }.joined(separator: " ")
    return """
      if [ -f \(helper) ]; then
        for python in \(pythons); do
          if [ -x "$python" ] && [ "$(stat -Lc %u "$python" 2>/dev/null)" = 0 ]; then
            sudo -n "$python" -I \(helper)\(options) uninstall --user "$(id -un)" </dev/null >/dev/null 2>&1 || true
            break
          fi
        done
      fi

      """
  }

  /// Runs `script` with `sh` there and returns its standard output. Every
  /// SSH use goes through here; the unit's name goes into shell lines and the
  /// unit file, so it must be plain. `onLine` is given each line of its output as it arrives.
  func ssh(_ target: Target, input: URL? = nil, onLine: (@Sendable (String) -> Void)? = nil,
           script: String) async throws -> String {
    guard Self.isPlain(instance ?? "", extra: "._-") else { throw Failure(description: "\(unit) is not a plain unit name.") }
    let arguments = try sshArguments(target, script: script)
    let result = await ChildProcess.run("/usr/bin/ssh", arguments, mergeErrors: false, input: input, timeout: .seconds(600),
                                        onLine: onLine)
    guard result.status == 0 else {
      let detail = result.errors.trimmingCharacters(in: .whitespacesAndNewlines)
      throw Failure(description: "SSH to \(target.host) failed\(detail.isEmpty ? "" : ": " + String(detail.suffix(600)))")
    }
    return result.output
  }

  /// SSH's arguments for running `script` there: the host and user as given,
  /// and nothing that overrides the person's SSH settings. The host must be an
  /// IP address or a plain DNS name, the user a plain login name and the
  /// machine id plain, so none can be read as an option or shell.
  func sshArguments(_ target: Target, script: String) throws -> [String] {
    guard Self.isPlainHost(target.host) else { throw Failure(description: "\(target.host) is not an IP address or a DNS name.") }
    if let user = target.user, !user.isEmpty, !Self.isPlain(user, extra: "._-") {
      throw Failure(description: "\(user) is not a plain user name.")
    }
    var script = script
    if let machineID = target.machineID {
      guard !machineID.isEmpty, Self.isPlain(machineID, extra: "-") else { throw Failure(description: "\(machineID) is not a machine id.") }
      script = """
        if [ "$(cat "$HOME/.local/share/\(unit)/data/machine-id" 2>/dev/null)" != "\(machineID)" ]; then
          echo "\(target.host) is not this machine: its Woven server (\(unit)) is another machine's or is not installed there." >&2
          exit 97
        fi
        """ + "\n" + script
    }
    var arguments = ["-o", "BatchMode=yes", "-o", "ConnectTimeout=15", "-o", "ServerAliveInterval=15"]
    if let user = target.user, !user.isEmpty { arguments += ["-l", user] }
    // SSH joins its arguments into one command line for the remote shell.
    return arguments + ["--", target.host, "sh -c " + Self.quoted(script)]
  }

  static func quoted(_ text: String) -> String {
    "'" + text.replacingOccurrences(of: "'", with: "'\\''") + "'"
  }

  /// Letters, digits and `extra`, not starting with `-`. Empty is plain.
  private static func isPlain(_ text: String, extra: String) -> Bool {
    !text.hasPrefix("-") && text.unicodeScalars.allSatisfy {
      ($0.isASCII && CharacterSet.alphanumerics.contains($0)) || extra.unicodeScalars.contains($0)
    }
  }

  /// An IPv4 or IPv6 address, or a DNS name of letters, digits, hyphens and dots.
  static func isPlainHost(_ host: String) -> Bool {
    var v4 = in_addr(), v6 = in6_addr()
    if inet_pton(AF_INET, host, &v4) == 1 || inet_pton(AF_INET6, host, &v6) == 1 { return true }
    let labels = host.split(separator: ".", omittingEmptySubsequences: false)
    return !host.isEmpty && host.count <= 253 && labels.allSatisfy { label in
      !label.isEmpty && label.count <= 63 && !label.hasPrefix("-") && !label.hasSuffix("-")
        && isPlain(String(label), extra: "-")
    }
  }
}
