import Foundation
import Synchronization

/// A quit after bootout must leave enough evidence for another app process
/// to finish replacing the job, even if the old server execs during shutdown.
@main
struct ServerLaunchAgentTests {
    static func main() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "server.plist")
        let old = Data("previous".utf8), new = Data("current".utf8)
        try old.write(to: file)
        let interrupted = ServerLaunchAgent(label: "test.server", file: file) { command in
            if command[0] == "bootout" { throw CancellationError() }
            return 0
        }
        do {
            try await interrupted.start(with: new)
            preconditionFailure("Expected the handoff to be interrupted")
        } catch is CancellationError {}
        let saved = try Data(contentsOf: file)
        precondition(saved == old)

        let loaded = Mutex(true)
        let commands = Mutex<[String]>([])
        let resumed = ServerLaunchAgent(label: "test.server", file: file) { command in
            if command[0] == "print" { return loaded.withLock { $0 ? 0 : 113 } }
            commands.withLock { $0.append(command[0]) }
            switch command[0] {
            case "bootout": return EALREADY // Still registered until the replacement gets SIGTERM.
            case "kill":
                precondition(command[1] == "SIGTERM")
                loaded.withLock { $0 = false }
            case "bootstrap":
                let job = try Data(contentsOf: file)
                precondition(job == new)
                loaded.withLock { precondition(!$0); $0 = true }
            case "kickstart": precondition(!command.contains("-k"))
            default: preconditionFailure()
            }
            return 0
        }
        try await resumed.start(with: new)
        precondition(commands.withLock { $0 == ["bootout", "kill", "bootstrap", "kickstart"] })
        commands.withLock { $0 = [] }
        // A registered job may have been deliberately stopped.
        try await resumed.start(with: new, onlyIfMissing: true)
        precondition(commands.withLock { $0.isEmpty })
        try await resumed.start(with: new)
        precondition(commands.withLock { $0 == ["kickstart"] })
        loaded.withLock { $0 = false }
        try await resumed.start(with: new, onlyIfMissing: true)
        precondition(commands.withLock { $0 == ["kickstart", "bootstrap"] })
        let unloading = ServerLaunchAgent(label: "test.server", file: file) { command in
            switch command[0] {
            case "print": return loaded.withLock { $0 ? 0 : 113 }
            case "bootout": loaded.withLock { $0 = false }; return EINPROGRESS
            case "bootstrap": loaded.withLock { $0 = true }; return 0
            case "kickstart": return 0
            default: preconditionFailure()
            }
        }
        try await unloading.start(with: old)
        let installed = try Data(contentsOf: file)
        precondition(installed == old)
        try new.write(to: file)

        // A refusal is different from a pending unload. Leave the live
        // service alone and preserve its configuration for Try Again.
        let refused = ServerLaunchAgent(label: "test.server", file: file) { command in
            switch command[0] {
            case "print": return 0
            case "bootout": return EPERM
            default: preconditionFailure("Unexpected action after bootout failed")
            }
        }
        do {
            try await refused.start(with: old)
            preconditionFailure("Expected bootout to be refused")
        } catch { precondition((error as NSError).code == EPERM) }
        let unchanged = try Data(contentsOf: file)
        precondition(unchanged == new)

        // A vanishing service between print and kickstart needs a fresh job.
        let vanished = ServerLaunchAgent(label: "test.server", file: file) { command in
            switch command[0] {
            case "print": return loaded.withLock { $0 ? 0 : 113 }
            case "kickstart": loaded.withLock { $0 = false }; return ESRCH
            case "bootstrap": loaded.withLock { $0 = true }; return 0
            default: preconditionFailure()
            }
        }
        try await vanished.start(with: new)
        precondition(loaded.withLock { $0 })
        print("Server launch agent handoff passed.")
    }
}
