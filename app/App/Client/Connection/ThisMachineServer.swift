import Foundation
import WovenProtocol

/// Each process captures the signed app's identity at startup. Reading the
/// on-disk plist separately detects an update replacing a running app.
struct AppRelease: Equatable, Sendable {
    let version: String
    let build: String

    private init(_ info: [String: Any]) {
        version = info["CFBundleShortVersionString"] as? String ?? "dev"
        let number = info["CFBundleVersion"] as? String ?? "dev"
        let revision = info["WovenMatterSourceRevision"] as? String ?? ""
        build = revision.isEmpty ? number : number + "-" + revision
    }

    static let running = AppRelease(Bundle.main.infoDictionary ?? [:])

    static var installed: AppRelease? {
        let url = Bundle.main.bundleURL.appending(path: "Contents/Info.plist")
        guard let data = try? Data(contentsOf: url),
              let info = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              info["CFBundleShortVersionString"] is String, info["CFBundleVersion"] is String else { return nil }
        return AppRelease(info)
    }
}

/// This Mac's background server: the app's own signed program run with
/// `--server`, as a per-user launchd agent so it outlives the window. Closing
/// or quitting the UI leaves it and its sessions running; launchd restarts it
/// after a crash; any exit it chose stays stopped. macOS credits the job to
/// the app that bootstraps it, so the Dock's "Stop Running in Background" for
/// the quit app removes it; the next start loads it again.
///
/// The installed app's agent is a login item in ~/Library/LaunchAgents. A dev
/// instance has its own label, data folder and socket (its bundle identifier
/// is its own), keeps its job file in its data folder so it never starts at
/// login, and offers the stand-in runtime. It stays off the tailnet unless its
/// data folder holds `tailnet-port` (written by `build_and_run.sh --port`):
/// then it listens on that port and finds only servers on that port, and on
/// each port listed in `tailnet-peer-ports`, another instance on this Mac.
enum ThisMachineServer {
    static var label: String { (Bundle.main.bundleIdentifier ?? "wovenmatter.desktop") + ".server" }
    static var dataFolder: URL { AppDataFolder.url }
    /// The server makes it at start, in the data folder's socket directory.
    static var socketPath: String { SocketFolder.directory(for: dataFolder).appending(path: "server.sock").path }
    static var isDevelopmentInstance: Bool { !(AppDataFolder.developmentInstance ?? "").isEmpty }

    private static var domain: String { "gui/\(getuid())" }
    private static var service: String { domain + "/" + label }

    private static var jobFile: URL {
        isDevelopmentInstance
            ? dataFolder.appending(path: label + ".plist")
            : FileManager.default.homeDirectoryForCurrentUser.appending(path: "Library/LaunchAgents/" + label + ".plist")
    }

    /// A normal launch reuses the current server. A mismatched hello calls
    /// for a fresh registration even if the plist on disk is already correct.
    static func start(reload: Bool = false) async throws {
        try await Task.detached(priority: .userInitiated) {
            guard AppRelease.installed == AppRelease.running else {
                throw Failure("Woven Matter has changed on disk. Quit and reopen the installed app.")
            }
            let changed = try writeJob()
            if try launchctl(["print", service]) != 0 {
                try checked(["bootstrap", domain, jobFile.path])
            } else if changed || reload {
                try checked(["bootout", service])
                try await waitUntilUnloaded()
                try checked(["bootstrap", domain, jobFile.path])
            }
            try checked(["kickstart", service])
        }.value
    }

    /// The UI and server rendezvous once per install. The ID belongs to a
    /// single process, so a stale file can never restart a later manual Stop.
    private static var handoff: URL { dataFolder.appending(path: "server-update") }

    @MainActor
    static func stopForUpdate(_ server: ServerConnection, confirmed: Bool) async throws {
        guard server.isConnected, let id = server.remote?.serverID else { throw ClientError.notConnected }
        try Data(id.utf8).write(to: handoff, options: .atomic)
        do {
            _ = try await server.call(PrepareAppUpdate(stop: true, confirmed: confirmed))
            let deadline = ContinuousClock.now + .seconds(exitTimeOut + 5)
            while ContinuousClock.now < deadline {
                if (try? String(contentsOf: handoff, encoding: .utf8)) == "stopped " + id { return }
                try await Task.sleep(for: .milliseconds(100))
            }
            throw Failure("The Woven server did not finish shutting down. Check the server log and try again.")
        } catch {
            cancelUpdate()
            throw error
        }
    }

    static func cancelUpdate() { try? FileManager.default.removeItem(at: handoff) }

    /// Runs in the independent server process after a clean shutdown. Keep
    /// the launchd job alive while Sparkle swaps the app. If installation is
    /// cancelled, fails or never finishes, resume the installed program.
    static func awaitReplacement(id: String) async -> Bool {
        guard (try? String(contentsOf: handoff, encoding: .utf8)) == id else { return false }
        let stopped = "stopped " + id
        do { try Data(stopped.utf8).write(to: handoff, options: .atomic) }
        catch { return true }
        let deadline = ContinuousClock.now + .seconds(180)
        while ContinuousClock.now < deadline, (try? String(contentsOf: handoff, encoding: .utf8)) == stopped {
            if let installed = AppRelease.installed, installed != AppRelease.running { break }
            try? await Task.sleep(for: .milliseconds(250))
        }
        cancelUpdate()
        return true
    }

    /// Seconds launchd gives the server to end after SIGTERM before killing it.
    private static let exitTimeOut = 60

    /// bootout returns once the old server is signalled, and launchd refuses
    /// the new job until the old one has exited and been removed.
    private static func waitUntilUnloaded() async throws {
        let deadline = ContinuousClock.now + .seconds(exitTimeOut + 5)
        while try launchctl(["print", service]) == 0 {
            guard ContinuousClock.now < deadline else {
                throw Failure("The previous Woven server did not stop. Wait a moment and try again.")
            }
            try await Task.sleep(for: .milliseconds(100))
        }
    }

    private struct Failure: LocalizedError {
        let errorDescription: String?
        init(_ message: String) { errorDescription = message }
    }

    private static func arguments() -> [String] {
        // Keep the job stable across releases. The server reports its own
        // build, so an already updated server need not be restarted again.
        var arguments = [Bundle.main.executableURL?.path ?? "", ServerEntry.argument, dataFolder.path]
        if isDevelopmentInstance {
            arguments += ["--folders", dataFolder.appending(path: "Folders").path, "--stand-in-runtime",
                          "--instance", AppDataFolder.developmentInstance ?? "dev"]
            if let text = try? String(contentsOf: dataFolder.appending(path: "tailnet-port"), encoding: .utf8),
               let port = Int(text.trimmingCharacters(in: .whitespacesAndNewlines)) {
                arguments += ["--listen", "auto", "--port", String(port)]
                let peers = (try? String(contentsOf: dataFolder.appending(path: "tailnet-peer-ports"), encoding: .utf8)) ?? ""
                for peer in peers.split(whereSeparator: \.isWhitespace) where Int(peer) != nil {
                    arguments += ["--peer-port", String(peer)]
                }
            } else {
                arguments += ["--tailnet", "none"]
            }
        } else {
            arguments += ["--listen", "auto"]
        }
        return arguments
    }

    /// Writes the job file; true when it changed.
    private static func writeJob() throws -> Bool {
        let log = dataFolder.appending(path: "server.log").path
        let job: [String: Any] = [
            "Label": label,
            "ProgramArguments": arguments(),
            "RunAtLoad": true,
            // Restarted after a crash only: a clean stop, a start that failed and
            // a machine another one removed all stay stopped.
            "KeepAlive": ["Crashed": true],
            "ThrottleInterval": 5,
            "ExitTimeOut": exitTimeOut,
            "LimitLoadToSessionType": "Aqua",
            "ProcessType": "Background",
            "WorkingDirectory": dataFolder.path,
            "StandardOutPath": log,
            "StandardErrorPath": log,
        ]
        let data = try PropertyListSerialization.data(fromPropertyList: job, format: .xml, options: 0)
        try FileManager.default.createDirectory(at: dataFolder, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: jobFile.deletingLastPathComponent(), withIntermediateDirectories: true)
        if (try? Data(contentsOf: jobFile)) == data { return false }
        try data.write(to: jobFile, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: jobFile.path)
        return true
    }

    private static func checked(_ arguments: [String]) throws {
        let status = try launchctl(arguments)
        guard status == 0 else {
            throw NSError(domain: "ThisMachineServer", code: Int(status), userInfo: [
                NSLocalizedDescriptionKey: "The Woven server could not be started (launchctl \(arguments[0]) \(status))."
            ])
        }
    }

    private static func launchctl(_ arguments: [String]) throws -> Int32 {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        process.arguments = arguments
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        return process.terminationStatus
    }
}
