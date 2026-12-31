import Foundation
import WovenProtocol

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
/// `loopback-port` (`--loopback`) opens it to this Mac alone instead, for the
/// Simulator, and never asks Tailscale.
enum ThisMachineServer {
    static var label: String { (Bundle.main.bundleIdentifier ?? "wovenmatter.desktop") + ".server" }
    static var dataFolder: URL { AppDataFolder.url }
    /// The server makes it at start, in the data folder's socket directory.
    static var socketPath: String { SocketFolder.directory(for: dataFolder).appending(path: "server.sock").path }
    static var isDevelopmentInstance: Bool { !(AppDataFolder.developmentInstance ?? "").isEmpty }

    private static var jobFile: URL {
        isDevelopmentInstance
            ? dataFolder.appending(path: label + ".plist")
            : FileManager.default.homeDirectoryForCurrentUser.appending(path: "Library/LaunchAgents/" + label + ".plist")
    }

    private static var agent: ServerLaunchAgent { ServerLaunchAgent(label: label, file: jobFile) }
    @MainActor private static var starting: (task: Task<Void, Error>, onlyIfMissing: Bool)?

    /// Share the handoff across windows, retries and Settings.
    @MainActor static func start(onlyIfMissing: Bool = false) async throws {
        if let starting {
            // An explicit Start must also start a loaded but stopped job,
            // even when the preceding recovery attempt failed.
            if starting.onlyIfMissing && !onlyIfMissing {
                _ = try? await starting.task.value
                return try await start()
            }
            return try await starting.task.value
        }
        let task = Task {
            defer { starting = nil }
            try await Task.detached(priority: .userInitiated) {
                try FileManager.default.createDirectory(at: dataFolder, withIntermediateDirectories: true)
                try await agent.start(with: jobData(), onlyIfMissing: onlyIfMissing)
            }.value
        }
        starting = (task, onlyIfMissing)
        try await task.value
    }

    private static func arguments() -> [String] {
        var arguments = [Bundle.main.executableURL?.path ?? "", ServerEntry.argument, dataFolder.path]
        if isDevelopmentInstance {
            arguments += ["--folders", dataFolder.appending(path: "Folders").path, "--stand-in-runtime",
                          "--instance", AppDataFolder.developmentInstance ?? "dev"]
            let loopback = savedPort(in: "loopback-port")
            if let port = loopback ?? savedPort(in: "tailnet-port") {
                arguments += loopback == nil ? ["--listen", "auto"] : ["--tailnet", "loopback"]
                arguments += ["--port", String(port)]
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

    private static func savedPort(in file: String) -> Int? {
        (try? String(contentsOf: dataFolder.appending(path: file), encoding: .utf8))
            .flatMap { Int($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
    }

    private static func jobData() throws -> Data {
        let log = dataFolder.appending(path: "server.log").path
        let job: [String: Any] = [
            "Label": label,
            "ProgramArguments": arguments(),
            "RunAtLoad": true,
            // Restarted after a crash only: a clean stop, a start that failed and
            // a machine another one removed all stay stopped.
            "KeepAlive": ["Crashed": true],
            "ThrottleInterval": 5,
            "ExitTimeOut": ServerLaunchAgent.exitTimeOut,
            "LimitLoadToSessionType": "Aqua",
            // Not Background: the sessions' tools (agents, compilers) inherit the
            // server's background QoS and would run on the efficiency cores only.
            "ProcessType": "Standard",
            "WorkingDirectory": dataFolder.path,
            "StandardOutPath": log,
            "StandardErrorPath": log,
        ]
        return try PropertyListSerialization.data(fromPropertyList: job, format: .xml, options: 0)
    }
}
