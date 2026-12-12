import Foundation
import WovenLibrary
import WovenProtocol
#if canImport(Glibc)
import Glibc
#endif

/// Installs, updates and uninstalls the Linux server on another machine over
/// SSH, with the person's own SSH setup. The server runs there as a systemd
/// user unit, `woven-server` (a development instance appends its name), with
/// everything under ~/.local/share/<unit>: the release (the static binary and
/// the resources its child processes need: Pi Durable, the bots runtime, the
/// harness catalog and adapters), Node, and the data folder, which an update keeps.
///
/// The release is put together at install from this Mac: the static
/// `woven-server` for the target's architecture, which the app carries in
/// `bundle` (`linux-<arch>/woven-server`), and this Mac's own copy of
/// the resources, without its Node and npm. The target downloads the official
/// Linux Node that `bundle/node.json` names from nodejs.org and checks it
/// against the SHA-256 recorded there.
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
  /// Where Pi Durable, the bots runtime and the harness files come from.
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

  /// Identifies the process that actually started on Linux. A machine id
  /// alone survives a restart and says nothing about which server answered.
  struct Activation: Equatable, Sendable {
    var machineID: String
    var serverID: String
    var appVersion: String
  }

  enum Admission: Sendable { case checked, requireStopped }

  /// Stage everything before checking for busy work one last time. The
  /// previous server stays up while we transfer and verify the payload.
  func install(on target: Target, progress: @escaping @Sendable (InstallStage) -> Void = { _ in },
               beforeStarting: @Sendable () async throws -> Admission = { .requireStopped }) async throws -> Activation {
    guard !appVersion.isEmpty, Self.isPlain(appVersion, extra: ".-+") else {
      throw Failure(description: "The app release is missing or invalid.")
    }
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
      Environment=PATH=\(path.isEmpty ? "/usr/local/bin:/usr/bin:/bin" : path):%h/.local/share/\(unit)/\(nodeFolder)/bin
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
    let receipt = UUID().uuidString
    let digest = try Library.digest(ofFile: bundle.appendingPathComponent("linux-\(arch)/woven-server"))
    _ = try await ssh(target, input: upload, onLine: { line in
      if let stage = Self.stage(marked: line) { progress(stage) }
    }, script: """
      set -eu
      root="\(root)"
      mkdir -p "$root/data" "$HOME/.config/systemd/user"
      \(Self.lock)
      rm -rf "$root/release.next"
      mkdir -p "$root/release.next/resources"
      tar -xzf - -C "$root/release.next/resources"
      mv "$root/release.next/resources/woven-server" "$root/release.next/woven-server"
      chmod 0755 "$root/release.next/woven-server"
      [ "$(sha256sum "$root/release.next/woven-server" | cut -d ' ' -f 1)" = "\(digest)" ] \\
        || { echo "The Linux server did not match the one in this Mac’s app." >&2; exit 1; }
      # Node from nodejs.org, checked against the SHA-256 this Mac carries.
      node="$root/\(nodeFolder)"
      if [ ! -x "$node/bin/node" ]; then
        echo "\(Self.marker)node"
        rm -rf "$root/node.next"
        mkdir -p "$root/node.next" "$root/node"
        url="https://nodejs.org/dist/v\(nodeVersion)/\(nodeName).tar.gz"
        if command -v curl >/dev/null 2>&1; then curl -fsSL --retry 3 -o "$root/node.next/node.tar.gz" "$url"
        elif command -v wget >/dev/null 2>&1; then wget -q -O "$root/node.next/node.tar.gz" "$url"
        else echo "Downloading Node needs curl or wget." >&2; exit 1
        fi
        [ "$(sha256sum "$root/node.next/node.tar.gz" | cut -d ' ' -f 1)" = "\(nodeSHA256)" ] \\
          || { echo "The Node download from nodejs.org does not match its SHA-256." >&2; exit 1; }
        tar -xzf "$root/node.next/node.tar.gz" --strip-components=1 -C "$root/node.next" \\
          "\(nodeName)/bin" "\(nodeName)/lib" "\(nodeName)/LICENSE"
        rm "$root/node.next/node.tar.gz"
        rm -rf "$node"
        mv "$root/node.next" "$node"
      fi
      # Node must run here (a bare system can lack a library it needs) before the running server is replaced.
      "$node/bin/node" --version >/dev/null
      # Resources.npm finds Node's npm beside the resources.
      ln -s "$node" "$root/release.next/resources/node"
      echo "\(receipt)" > "$root/release.next/staged"
      """)
    let admission = try await beforeStarting()
    progress(.starting)
    let installed = try await ssh(target, script: activationScript(unitText: unitText, receipt: receipt,
                                                                   nodeFolder: nodeFolder, machineID: target.machineID,
                                                                   admission: admission))
    if linger == "no" {
      // Without lingering the unit stops when the person logs out there.
      _ = try? await ssh(target, script: "loginctl enable-linger \"$(id -un)\"")
    }
    return try activation(installed, on: target)
  }

  /// Serializes installs from all Macs, including two SSH aliases for the
  /// same machine. The receipt keeps a superseded upload from activating.
  private static let lock = """
    exec 9>"$root/install.lock"
    command -v flock >/dev/null || { echo "Installing the server needs flock." >&2; exit 1; }
    flock -n 9 || { echo "Another install is in progress on this machine." >&2; exit 1; }
    """

  /// The server writes server-ready after opening the library and starting
  /// its listeners. Only accept the new executable and systemd's current PID.
  /// The old release and unit stay available until the new one is ready.
  func activationScript(unitText: String, receipt: String, nodeFolder: String, machineID: String?,
                        admission: Admission = .checked) -> String {
    """
    set -eu
    root="$HOME/.local/share/\(unit)"
    \(Self.lock)
    [ "$(cat "$root/release.next/staged")" = "\(receipt)" ] \\
      || { echo "Another install replaced the staged server." >&2; exit 1; }
    cd "$root"
    service="\(unit).service"
    file="$HOME/.config/systemd/user/$service"
    # Without a peer's final check, only repair a verifiably stopped service.
    if [ "\(admission == .requireStopped ? "yes" : "no")" = yes ] && { [ -f "$file" ] || [ -d release ]; }; then
      state="$(systemctl --user show "$service" -p SubState --value)"
      case "$state" in
        dead|failed|auto-restart) [ "$(systemctl --user show "$service" -p MainPID --value)" = 0 ] || exit 1 ;;
        *) echo "Reconnect this device before updating its running server." >&2; exit 1 ;;
      esac
      old="$(sed -n 's/^ExecStart=.* --app-version \\([^ ]*\\).*/\\1/p' "$file")"
      [ -z "$old" ] || [ "$(printf '%s\\n' "$old" "\(appVersion)" | sort -V | tail -1)" = "\(appVersion)" ] \\
        || { echo "Update this Mac before replacing a newer server." >&2; exit 1; }
    fi
    cat > "$file.next" <<'WOVEN_UNIT'
    \(unitText)
    WOVEN_UNIT
    rm -rf release.previous
    rm -f "$file.previous"
    if [ -f "$file" ]; then cp "$file" "$file.previous"; fi
    # Once the candidate begins opening the library it may convert it.
    # An old executable must never run on that data, even on a timeout.
    starting=no
    recover() {
      trap - EXIT
      trap '' HUP INT TERM PIPE
      set +e
      if [ "$starting" = yes ]; then
        if [ ! -f data/server-opening ]; then
          systemctl --user stop "$service" >/dev/null 2>&1 || exit 1
          if [ -f data/server-opening ]; then systemctl --user restart "$service" >/dev/null 2>&1; fi
        fi
        # Recheck after stop: the process may have entered Library.open meanwhile.
        if [ -f data/server-opening ]; then
          echo "The new server began opening the library but readiness was not verified. Check its log." >&2 || true
          exit 1
        fi
      fi
      if [ -d release.previous ]; then
        systemctl --user stop "$service" >/dev/null 2>&1 || exit 1
        rm -rf release && mv release.previous release || exit 1
        if [ -f "$file.previous" ]; then mv "$file.previous" "$file" || exit 1; fi
        systemctl --user daemon-reload >/dev/null 2>&1 && systemctl --user restart "$service" >/dev/null 2>&1 || exit 1
        echo "The new server did not start. Restart requested for the previous release." >&2 || true
      elif [ -d release.next ]; then
        if [ -d release ]; then systemctl --user restart "$service" >/dev/null 2>&1; fi
      else
        systemctl --user disable --now "$service" >/dev/null 2>&1 || true
      fi
      exit 1
    }
    trap recover EXIT HUP INT TERM
    if [ -f "$file" ] || [ -d release ]; then systemctl --user stop "$service"; fi
    if [ -d release ]; then mv release release.previous; fi
    mv release.next release
    mv "$file.next" "$file"
    rm -f data/server-ready data/server-opening
    systemctl --user daemon-reload
    systemctl --user enable "$service" >/dev/null
    starting=yes
    systemctl --user restart "$service"
    i=0
    while [ "$i" -lt 60 ]; do
      if [ -s data/server-ready ]; then
        read -r pid version server < data/server-ready
        [ "$pid" = "$(systemctl --user show "$service" -p MainPID --value)" ]
        [ "/proc/$pid/exe" -ef release/woven-server ]
        [ "$version" = "\(appVersion)" ] && [ -n "$server" ] || exit 1
        machine="$(cat data/machine-id)"
        [ -n "$machine" ]
        \(machineID.map { "[ \"$machine\" = \"\($0)\" ]" } ?? "")
        trap - EXIT HUP INT TERM
        echo "$machine $server"
        rm -rf release.previous "$file.previous" || true
        for other in "$root/node"/*; do [ "$other" = "$root/\(nodeFolder)" ] || rm -rf "$other" || true; done
        exit 0
      fi
      sleep 1
      i=$((i + 1))
    done
    exit 1
    """
  }

  /// What the install script prints before each stage it reaches.
  static let marker = "woven-install-stage: "

  static func stage(marked line: String) -> InstallStage? {
    line.hasPrefix(marker) ? InstallStage(rawValue: String(line.dropFirst(marker.count))) : nil
  }

  /// A fresh launch has two identifiers. Never treat a surviving machine-id
  /// or a stage line alone as acknowledgement of an update.
  func activation(_ output: String, on target: Target) throws -> Activation {
    let fields = output.split(whereSeparator: \.isWhitespace)
    guard fields.count == 2, UUID(uuidString: String(fields[1])) != nil,
          target.machineID == nil || target.machineID == String(fields[0]) else {
      throw Failure(description: "Could not verify the new server on \(target.host).")
    }
    return Activation(machineID: String(fields[0]), serverID: String(fields[1]), appVersion: appVersion)
  }

  /// One gzip tar for SSH's standard input, unpacked there into the release's
  /// resources: `woven-server` for `arch` and, from `resources`, Pi Durable
  /// without this Mac's Node and npm, the bots runtime and the harness files.
  /// No Claude engine package and no tests, so a source checkout sends the same.
  func payload(arch: String, in staging: URL) async throws -> URL {
    let server = bundle.appendingPathComponent("linux-\(arch)", isDirectory: true)
    guard FileManager.default.fileExists(atPath: server.appendingPathComponent("woven-server").path) else {
      throw Failure(description: "This Mac does not carry the Linux server for \(arch).")
    }
    let upload = staging.appendingPathComponent("release.tar.gz")
    // `^` anchors at the top, so the packages' own lib, bin and test folders stay.
    let excluded = ["^default-agent/bin", "^default-agent/lib", "^default-agent/test", "^bots/test",
                    "@anthropic-ai/claude-agent-sdk-*-*", ".DS_Store"]
    let packed = await ChildProcess.run("/usr/bin/tar", ["-czf", upload.path, "--no-mac-metadata", "--no-xattrs"]
                                          + excluded.flatMap { ["--exclude", $0] }
                                          + ["-C", server.path, "woven-server", "-C", resources.path, "default-agent", "bots", "harnesses"],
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

  /// Before the server goes: the bots' container engine of this account, by
  /// its installed root-owned copy, where sudo needs no password. It never
  /// asks, and a failure leaves the engine as it is. The UI asks the server
  /// to remove it first; this is for a server that could not be asked.
  static func engineRemoval(instance: String?) -> String {
    let helper = "/usr/local/lib/woven-bots-engine\(instance.map { "-" + $0 } ?? "")/bots-engine"
    let options = instance.map { " --instance \($0)" } ?? ""
    return """
      if [ -f \(helper) ]; then
        for python in \(BotsEngineSudo.folders.map { $0 + "/python3" }.joined(separator: " ")); do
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
