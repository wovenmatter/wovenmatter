import Foundation
import Synchronization
import WovenServerKit

/// The app's own signed program run as this Mac's background server
/// (`--server DATA-FOLDER …`). It runs `WovenServerKit` and nothing of the UI,
/// so the permissions macOS grants Woven Matter cover the server and every
/// process it starts. This is the only file in the app that imports the server.
enum ServerEntry {
    static let argument = "--server"

    /// The key this Mac's server keeps for its window's browser sign-ins,
    /// from the Keychain, which gives it only to this program.
    static func browserWindowKey(machine: String) -> Data? {
        try? KeychainSecretStore(account: machine).read(browserWindowSecret)
    }

    static func run(_ arguments: [String]) -> Never {
        // The harness catalog, Pi Durable and the bots runtime ship inside the
        // app, with the Node that runs them.
        if let resources = Bundle.main.resourcePath {
            setenv("WOVEN_RESOURCES", resources, 0)
            setenv("WOVEN_NODE", resources + "/default-agent/bin/node", 0)
        }
        let release = AppRelease.running
        let replaced = ReplacedApp(started: release)
        Task.detached {
            do {
                // The status `run` returns: a machine another one removed exits
                // with `removedStatus`, and launchd, which restarts the server only
                // after a crash, leaves it stopped.
                let status = try await ServerCommand.run(arguments, bundledVersion: release.version, appBuild: release.build) { id in
                    if await ThisMachineServer.awaitReplacement(id: id) { try restart(arguments) }
                }
                if status == 0, replaced.found.withLock({ $0 }) { try restart(arguments) }
                exit(status)
            } catch {
                FileHandle.standardError.write(Data("woven-server: \(error)\n".utf8))
                exit(2)
            }
        }
        dispatchMain()
    }

    /// If Sparkle replaced the app without reopening its UI, the independent
    /// server still switches over. A normal launch checks the hello at once.
    private final class ReplacedApp: Sendable {
        let found = Mutex(false)

        init(started: AppRelease) {
            Task.detached { [self] in
                while true {
                    try? await Task.sleep(for: .seconds(30))
                    guard let now = AppRelease.installed, now != started else { continue }
                    found.withLock { $0 = true }
                    kill(getpid(), SIGTERM)
                    return
                }
            }
        }
    }

    private static func restart(_ arguments: [String]) throws {
        guard let program = Bundle.main.executableURL?.path else { throw CocoaError(.fileNoSuchFile) }
        let pointers = ([program, argument] + arguments).map { strdup($0) } + [nil]
        execv(program, pointers)
        throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }
}
