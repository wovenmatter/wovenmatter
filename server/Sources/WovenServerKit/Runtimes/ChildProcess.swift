import Foundation
import Synchronization
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// Splits what a process writes into lines. Each byte is looked at once,
/// however many writes a line comes in.
struct LineSplitter {
  /// The start of a line whose end has not come.
  private(set) var partial = Data()

  /// The lines `data` ends, without their ends.
  mutating func add(_ data: Data) -> [String] {
    var lines: [String] = []
    data.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
      guard let base = bytes.baseAddress else { return }
      var start = 0
      while start < bytes.count, let found = memchr(base + start, 10, bytes.count - start) {
        let end = base.distance(to: UnsafeRawPointer(found))
        if partial.isEmpty {
          lines.append(String(decoding: bytes[start..<end], as: UTF8.self))
        } else {
          partial.append(contentsOf: bytes[start..<end])
          lines.append(String(decoding: partial, as: UTF8.self))
          partial = Data()
        }
        start = end + 1
      }
      partial.append(contentsOf: bytes[start...])
    }
    return lines
  }

  mutating func dropPartial() { partial = Data() }
}

/// A runtime's process, talking newline-delimited text over stdio. It leads
/// its own process group, so stopping it also stops whatever it started.
final class ChildProcess: Sendable {
  /// Lines from its standard output, until it exits.
  let lines: AsyncStream<String>
  let pid: Int32
  private let process: Process
  private let input: FileHandle
  private let writes = DispatchQueue(label: "woven.child.write")

  /// The longest line accepted from a runtime.
  static let maximumLine = 64 << 20

  /// Starts `executable` with `arguments` in `directory`, with
  /// `ChildProcess.environment(environment)`. `use` is the harness CLI's it
  /// runs, which ends when the process does.
  init(executable: String, arguments: [String], directory: String, environment: [String: String],
       logFile: URL? = nil, use: CLIUpdates.Use? = nil) throws {
    let process = Process()
    // Foundation cannot put a child in its own process group; a shell that
    // turns on job control and then execs the command can.
    process.executableURL = URL(fileURLWithPath: "/bin/sh")
    process.arguments = ["-c", #"ulimit -c 0; set -m; exec "$@""#, "woven-runtime", executable] + arguments
    process.currentDirectoryURL = URL(fileURLWithPath: directory, isDirectory: true)
    process.environment = ChildProcess.environment(environment)
    let stdin = Pipe(), stdout = Pipe()
    process.standardInput = stdin
    process.standardOutput = stdout
    if let logFile {
      FileManager.default.createFile(atPath: logFile.path, contents: nil)
      process.standardError = (try? FileHandle(forWritingTo: logFile)) ?? FileHandle.nullDevice
    } else {
      process.standardError = FileHandle.nullDevice
    }
    if let use { process.terminationHandler = { _ in use.end() } }
    do { try process.run() } catch {
      use?.end()
      throw error
    }
    self.process = process
    self.pid = process.processIdentifier
    self.input = stdin.fileHandleForWriting
    #if canImport(Darwin)
    // A write to a runtime that has just exited fails, rather than ending this process.
    _ = fcntl(stdin.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
    #endif
    let (lines, continuation) = AsyncStream<String>.makeStream()
    self.lines = lines
    let output = stdout.fileHandleForReading
    Thread.detachNewThread {
      var splitter = LineSplitter()
      while true {
        let chunk = output.nextData
        if chunk.isEmpty { break }
        for line in splitter.add(chunk) where !line.isEmpty { continuation.yield(line) }
        if splitter.partial.count > ChildProcess.maximumLine { break }
      }
      continuation.finish()
    }
  }

  /// Writes one line to its standard input.
  func send(_ line: String) {
    let data = Data((line + "\n").utf8)
    let input = input
    writes.async { try? input.write(contentsOf: data) }
  }

  var isRunning: Bool { process.isRunning }

  /// Ends the process group: closes stdin once what was sent is written,
  /// then SIGTERM, then SIGKILL after a grace period. A child that stopped
  /// reading holds up nothing: the signals come regardless.
  func stop(grace: Duration = .seconds(2)) async {
    let input = input
    writes.async { try? input.close() }
    let pid = pid
    guard process.isRunning else { return }
    if killpg(pid, SIGTERM) != 0 { kill(pid, SIGTERM) }
    let deadline = ContinuousClock.now + grace
    while process.isRunning && ContinuousClock.now < deadline { try? await Task.sleep(for: .milliseconds(50)) }
    if process.isRunning {
      if killpg(pid, SIGKILL) != 0 { kill(pid, SIGKILL) }
    }
  }

  /// The environment a child of this server gets: the server's own, the
  /// search path below, git pointed at the server's GitHub files
  /// (`GitEnvironment`), then `extra`.
  static func environment(_ extra: [String: String] = [:]) -> [String: String] {
    var environment = ProcessInfo.processInfo.environment
    environment["PATH"] = searchPath(environment["PATH"])
    environment = GitEnvironment.added(to: environment)
    for (key, value) in extra { environment[key] = value }
    return environment
  }

  /// PATH with the places runtimes install themselves added, since a server
  /// started by the app has only the system's.
  static func searchPath(_ path: String?) -> String {
    let home = FileManager.default.homeDirectoryForCurrentUser.path
    var parts = (path ?? "/usr/bin:/bin:/usr/sbin:/sbin").split(separator: ":").map(String.init)
    for extra in ["\(home)/.local/bin", "\(home)/.grok/bin", "\(home)/.opencode/bin", "/opt/homebrew/bin", "/usr/local/bin"]
    where !parts.contains(extra) {
      parts.append(extra)
    }
    return parts.joined(separator: ":")
  }

  /// The first executable named `name` on the search path.
  static func find(_ name: String, path: String? = ProcessInfo.processInfo.environment["PATH"]) -> String? {
    if name.hasPrefix("/") { return FileManager.default.isExecutableFile(atPath: name) ? name : nil }
    for directory in searchPath(path).split(separator: ":") {
      let candidate = "\(directory)/\(name)"
      if FileManager.default.isExecutableFile(atPath: candidate) { return candidate }
    }
    return nil
  }

  /// Runs a command to completion and returns its exit status and output
  /// (standard error too, unless `mergeErrors` is false: it is then returned
  /// apart). `input` is a file given as its standard input. It never holds a
  /// thread while it waits. At `timeout` the command is stopped, and this returns
  /// the status -1 once it has ended, or soon after when it can't be. With `leads`,
  /// for what uses a harness CLI, it is stopped as soon as the task that asked is
  /// cancelled too, and this returns only once it and all it started have ended.
  /// Another command whose asker is cancelled goes on by itself, up to `timeout`.
  /// `onLine` is given each line of its output as it arrives.
  @discardableResult
  static func run(_ executable: String, _ arguments: [String], directory: String? = nil,
                  environment: [String: String] = [:], mergeErrors: Bool = true, input: URL? = nil,
                  leads: Bool = false, timeout: Duration = .seconds(60),
                  onLine: (@Sendable (String) -> Void)? = nil) async -> (status: Int32, output: String, errors: String) {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: executable)
    process.arguments = arguments
    #if canImport(Darwin)
    // As in `init`. On Linux Foundation gives each child a group of its own.
    if leads {
      process.executableURL = URL(fileURLWithPath: "/bin/sh")
      process.arguments = ["-c", #"set -m; exec "$@""#, "woven-command", executable] + arguments
    }
    #endif
    if let directory { process.currentDirectoryURL = URL(fileURLWithPath: directory) }
    process.environment = ChildProcess.environment(environment)
    let output = Pipe(), errors = Pipe()
    process.standardOutput = output
    process.standardError = mergeErrors ? output : errors
    do {
      process.standardInput = try input.map { try FileHandle(forReadingFrom: $0) } ?? FileHandle.nullDevice
    } catch {
      return (-1, "", String(describing: error))
    }
    let pipes = mergeErrors ? [output] : [output, errors]
    // Finished once every pipe has been read to its end.
    let (reading, read) = AsyncStream<Void>.makeStream()
    let unread = Mutex(pipes.count)
    let collected = Mutex([Data(), Data()])
    let splitter = Mutex(LineSplitter())
    for (index, pipe) in pipes.enumerated() {
      pipe.fileHandleForReading.readabilityHandler = { handle in
        let data = handle.availableData
        if data.isEmpty {
          handle.readabilityHandler = nil
          if unread.withLock({ $0 -= 1; return $0 == 0 }) { read.finish() }
          return
        }
        collected.withLock { if $0[index].count < 1 << 20 { $0[index].append(data) } }
        guard index == 0, let onLine else { return }
        let lines = splitter.withLock { splitter in
          let lines = splitter.add(data)
          if splitter.partial.count > 1 << 20 { splitter.dropPartial() }
          return lines
        }
        for line in lines { onLine(line) }
      }
    }
    let (ended, finish) = AsyncStream<Int32>.makeStream(), late = Mutex(false)
    process.terminationHandler = { finish.yield($0.terminationStatus) }
    do { try process.run() } catch {
      for pipe in pipes { pipe.fileHandleForReading.readabilityHandler = nil }
      return (-1, "", String(describing: error))
    }
    let pid = process.processIdentifier
    let stop: @Sendable () -> Void = {
      guard !late.withLock({ late in defer { late = true }; return late }) else { return }
      Task.detached {
        // The shell leads the group only once it has run its first words.
        func all() -> Int32 { leads && getpgid(pid) == pid ? -pid : pid }
        var target = all()
        func runs() -> Bool {
          if target > 0 { target = all() }
          return target < 0 ? ProcessLife.runs(target) : process.isRunning && ProcessLife.runs(target)
        }
        if runs() { kill(target, SIGTERM) }
        let deadline = ContinuousClock.now + .seconds(2)
        while runs() {
          if ContinuousClock.now >= deadline { kill(target, SIGKILL) }
          if !leads, ContinuousClock.now >= deadline + .seconds(2) { break }
          try? await Task.sleep(for: .milliseconds(25))
        }
        finish.yield(-1)
      }
    }
    let timer = Task {
      try await Task.sleep(for: timeout)
      stop()
    }
    let end: @Sendable () async -> Int32? = {
      for await value in ended {
        // Stopped, it is over only once `stop` has seen it end.
        if late.withLock({ $0 }), value != -1 { continue }
        return value
      }
      return nil
    }
    // Waited for apart from the task that asked, its cancellation ends the command and not the wait.
    let value = leads ? await withTaskCancellationHandler { await Task.detached(operation: end).value } onCancel: { stop() } : await end()
    if value != nil { timer.cancel() }
    let status = value ?? -1
    // What was written just before the end is read first, for at most this
    // long: a process it left behind may keep a pipe open.
    let leftover = Task {
      try await Task.sleep(for: .milliseconds(50))
      read.finish()
    }
    for await _ in reading {}
    leftover.cancel()
    for pipe in pipes {
      pipe.fileHandleForReading.readabilityHandler = nil
      try? pipe.fileHandleForReading.close()
    }
    let data = collected.withLock { $0 }
    return (status, String(decoding: data[0].suffix(65536), as: UTF8.self), String(decoding: data[1].suffix(65536), as: UTF8.self))
  }

  /// Runs a shell command line.
  @discardableResult
  static func shell(_ command: String, timeout: Duration = .seconds(60)) async -> (status: Int32, output: String, errors: String) {
    await run("/bin/sh", ["-c", command], timeout: timeout)
  }
}

extension FileHandle {
  /// `availableData`, keeping nothing of it once it is let go. On a Mac each
  /// read otherwise stays in memory until its thread's autorelease pool ends,
  /// which is when a loop that reads for a process's whole life does.
  var nextData: Data {
    #if canImport(Darwin)
    autoreleasepool { availableData }
    #else
    availableData
    #endif
  }
}
