import Foundation
import WovenProtocol
import WovenServerCore
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// Runs the scripts apps are linked to on this machine, each request in a
/// process of its own, started in the script's folder.
struct DataScripts: AppDataScripts {
  /// Where a request and its answer are written while the script runs.
  let scratch: URL
  var limit = AppData.scriptLimit
  /// So one app that asks without end cannot fill the machine with processes.
  private let turns = ScriptTurns()

  init(scratch: URL, limit: Duration = AppData.scriptLimit) {
    self.scratch = scratch
    self.limit = limit
  }

  func checked(_ path: String) throws -> String {
    guard path.hasPrefix("/") else { throw ToolFailure("Give `dataScript` as an absolute path.") }
    let path = URL(fileURLWithPath: path).standardizedFileURL.path
    if let problem = Self.problem(with: path) { throw ToolFailure(problem) }
    return path
  }

  private static func problem(with path: String) -> String? {
    var isFolder: ObjCBool = false
    guard FileManager.default.fileExists(atPath: path, isDirectory: &isFolder), !isFolder.boolValue else {
      return "There is no data script at \(path)."
    }
    guard FileManager.default.isExecutableFile(atPath: path) else {
      return "The data script at \(path) is not executable. Run `chmod +x` on it."
    }
    return nil
  }

  func run(_ script: String, request: Data) async throws -> Data {
    // A caller that goes away does not end a script that may be saving.
    try await Task {
      await turns.enter(script)
      let result: Result<Data, any Error>
      do { result = .success(try await start(script, request: request)) } catch { result = .failure(error) }
      await turns.leave(script)
      return try result.get()
    }.value
  }

  private func start(_ script: String, request: Data) async throws -> Data {
    if let problem = Self.problem(with: script) { throw ProtocolError(.failed, problem) }
    let folder = scratch.appendingPathComponent("app-data-\(UUID().uuidString)", isDirectory: true)
    let manager = FileManager.default
    try manager.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    defer { try? manager.removeItem(at: folder) }
    let input = folder.appendingPathComponent("request"), output = folder.appendingPathComponent("answer")
    let errors = folder.appendingPathComponent("errors")
    try request.write(to: input)
    for file in [output, errors] { manager.createFile(atPath: file.path, contents: nil) }

    let process = Process()
    // As `ChildProcess`: a shell with job control gives the script its own process group.
    process.executableURL = URL(fileURLWithPath: "/bin/sh")
    process.arguments = ["-c", #"ulimit -c 0; set -m; exec "$@""#, "woven-app-data", script]
    process.currentDirectoryURL = URL(fileURLWithPath: script).deletingLastPathComponent()
    process.environment = ChildProcess.environment()
    process.standardInput = try FileHandle(forReadingFrom: input)
    process.standardOutput = try FileHandle(forWritingTo: output)
    process.standardError = try FileHandle(forWritingTo: errors)
    let (ended, finish) = AsyncStream<Void>.makeStream()
    process.terminationHandler = { _ in finish.finish() }
    do { try process.run() } catch {
      throw ProtocolError(.failed, "The app's data script could not start: \(error.localizedDescription)")
    }
    let limit = limit
    let watch = Task { () -> String? in
      let deadline = ContinuousClock.now + limit
      var problem: String?
      while problem == nil {
        try? await Task.sleep(for: .milliseconds(200))
        if Task.isCancelled { return nil }
        if ContinuousClock.now >= deadline {
          problem = "The app's data script took longer than \(limit.components.seconds) seconds and was stopped."
        } else if Self.size(output) > AppData.maximumAnswer || Self.size(errors) > AppData.maximumAnswer {
          problem = Self.tooLarge
        }
      }
      await Self.stop(process)
      return problem
    }
    for await _ in ended {}
    watch.cancel()
    if let problem = await watch.value { throw ProtocolError(.failed, problem) }
    guard process.terminationReason == .exit, process.terminationStatus == 0 else {
      let said = String(decoding: ((try? Data(contentsOf: errors)) ?? Data()).suffix(2000), as: UTF8.self)
        .trimmingCharacters(in: .whitespacesAndNewlines)
      throw ProtocolError(.failed, "The app's data script failed" + (said.isEmpty ? " (exit \(process.terminationStatus))." : ": \(said)"))
    }
    guard Self.size(output) <= AppData.maximumAnswer else { throw ProtocolError(.failed, Self.tooLarge) }
    return try Data(contentsOf: output)
  }

  /// Ends the script and everything it started, whichever of them goes first.
  private static func stop(_ process: Process) async {
    let group = process.processIdentifier
    func signal(_ number: Int32) { if killpg(group, number) != 0, process.isRunning { kill(group, number) } }
    signal(SIGTERM)
    for _ in 0..<40 {
      guard process.isRunning || killpg(group, 0) == 0 else { return }
      // Its own task, as the script's own end cancels the one waiting here.
      await Task.detached { try? await Task.sleep(for: .milliseconds(50)) }.value
    }
    signal(SIGKILL)
  }

  private static let tooLarge = "The app's data script answered with more than \(AppData.maximumAnswer >> 20) MB. Ask it for less at a time."

  private static func size(_ file: URL) -> Int {
    ((try? FileManager.default.attributesOfItem(atPath: file.path))?[.size] as? NSNumber)?.intValue ?? 0
  }
}

/// How many requests one script carries out at once; the others wait in order.
private actor ScriptTurns {
  private static let most = 6
  private var running: [String: Int] = [:]
  private var waiting: [String: [CheckedContinuation<Void, Never>]] = [:]

  func enter(_ script: String) async {
    if running[script, default: 0] < Self.most {
      running[script, default: 0] += 1
      return
    }
    await withCheckedContinuation { waiting[script, default: []].append($0) }
  }

  func leave(_ script: String) {
    if let next = waiting[script]?.first {
      waiting[script]?.removeFirst()
      next.resume()
      return
    }
    running[script, default: 1] -= 1
    if running[script] == 0 {
      running[script] = nil
      waiting[script] = nil
    }
  }
}
