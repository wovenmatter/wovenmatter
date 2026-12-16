import Foundation

/// One Mac server's launchd job. The file is also our record of which
/// configuration was loaded. Keep the previous file until removal finishes:
/// another window process may have to resume the handoff after a quit.
struct ServerLaunchAgent: Sendable {
    let label: String
    let file: URL
    var run: @Sendable ([String]) throws -> Int32 = launchctl
    private var domain: String { "gui/\(getuid())" }
    private var service: String { domain + "/" + label }
    static let exitTimeOut = 60

    func start(with job: Data, onlyIfMissing: Bool = false) async throws {
        let changed = (try? Data(contentsOf: file)) != job
        let loaded = try isLoaded()
        // A deliberate Stop leaves the service registered. Recovery must
        // never kickstart that job, even if the socket has disappeared.
        if onlyIfMissing && loaded { return }
        if loaded && changed {
            let status = try run(["bootout", service])
            if status != 0, status != EINPROGRESS, status != EALREADY, try isLoaded() {
                throw failure("bootout", status)
            }
            try await waitUntilUnloaded()
        }
        if changed {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try job.write(to: file, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        }
        if !loaded || changed { try checked(["bootstrap", domain, file.path]) }
        if onlyIfMissing { return }
        let status = try run(["kickstart", service])
        if status != 0 {
            // Removal can finish between print and kickstart. RunAtLoad
            // starts the server with the new registration.
            guard try !isLoaded() else { throw failure("kickstart", status) }
            try checked(["bootstrap", domain, file.path])
        }
    }

    private func isLoaded() throws -> Bool {
        let status = try run(["print", service])
        switch status {
        case 0: return true
        case 113, ESRCH: return false // launchctl service not found
        default: throw failure("print", status)
        }
    }

    /// bootout returns as soon as launchd signals the job. An older server
    /// could exec the replacement in that same PID while shutting down,
    /// losing the original signal. Ask it to stop again until launchd removes it.
    private func waitUntilUnloaded() async throws {
        let deadline = ContinuousClock.now + .seconds(Self.exitTimeOut + 5)
        var nextSignal = ContinuousClock.now + .seconds(1)
        while try isLoaded() {
            if ContinuousClock.now >= deadline { throw failure("bootout", ETIMEDOUT) }
            if ContinuousClock.now >= nextSignal {
                _ = try run(["kill", "SIGTERM", service])
                nextSignal = .now + .seconds(1)
            }
            try await Task.sleep(for: .milliseconds(100))
        }
    }

    private func checked(_ arguments: [String]) throws {
        let status = try run(arguments)
        if status != 0 { throw failure(arguments[0], status) }
    }

    private func failure(_ action: String, _ status: Int32) -> NSError {
        NSError(domain: "ThisMachineServer", code: Int(status), userInfo: [
            NSLocalizedDescriptionKey: "The Woven server could not be started (launchctl \(action) \(status))."
        ])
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
