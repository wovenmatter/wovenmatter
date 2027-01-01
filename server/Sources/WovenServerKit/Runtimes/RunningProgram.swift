import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

/// One program running on this machine, as far as it tells which
/// installation of a CLI it runs: a terminal's, say, which leaves no use in
/// `CLIUpdates`. Arguments are only compared with a folder, never kept or said.
struct RunningProgram: Equatable, Sendable {
  var pid: Int32
  /// The file it runs, with links followed.
  var path: String?
  /// What it was started with, its own name first. A program can write a title over them.
  var arguments: [String]?
  /// Where it works, which its relative arguments start from.
  var folder: String?

  /// What people know it by.
  var name: String {
    let name = ((arguments?.first ?? path ?? "") as NSString).lastPathComponent
    return name.isEmpty ? ((path ?? "") as NSString).lastPathComponent : String(name.prefix(40))
  }

  /// Whether it runs from `root`: its file is there, or it runs a script
  /// there, as Node does for an npm package. Nil when it can't be told, which
  /// says nothing of a CLI that is a program itself and not a script.
  func runs(from root: String) -> Bool? {
    if let path, CLIInstallation.inside(path, root) { return true }
    let runner = ((path ?? arguments?.first ?? "") as NSString).lastPathComponent
    let isNode = Self.isNode(runner)
    guard isNode || path == nil || Self.shells.contains(runner) else { return false }
    var unsure = false
    for argument in (arguments ?? []).prefix(17) where !argument.isEmpty && !argument.hasPrefix("-") {
      guard argument.hasPrefix("/") || folder != nil else { unsure = true; continue }
      let file = argument.hasPrefix("/") ? argument : folder! + "/" + argument
      // A script can be named without its extension.
      let real = CLIInstallation.real(file)
        ?? CLIInstallation.real((file as NSString).deletingLastPathComponent).map { $0 + "/" + (file as NSString).lastPathComponent }
      if let real, CLIInstallation.inside(real, root) { return true }
    }
    guard isNode else { return false }
    // Node that hides what it runs, such as Claude Code's, which titles itself, may run anything.
    guard !unsure, let name = arguments?.first, Self.isNode((name as NSString).lastPathComponent) else { return nil }
    return false
  }

  private static let shells: Set<String> = ["sh", "bash", "dash", "zsh", "ksh", "fish", "busybox"]
  /// What runs the JavaScript of an npm package.
  private static func isNode(_ name: String) -> Bool {
    name == "bun" || name == "deno" || name.wholeMatch(of: /node(js)?[-0-9.]*/) != nil
  }

  /// The others on this machine, or nil when they could not be listed.
  static func all() -> [RunningProgram]? {
    let own = getpid()
    #if canImport(Darwin)
    var pids = [pid_t](repeating: 0, count: Int(proc_listallpids(nil, 0)) + 256)
    let count = proc_listallpids(&pids, Int32(pids.count * MemoryLayout<pid_t>.stride))
    guard count > 0, Int(count) < pids.count else { return nil }
    var buffer = [UInt8](repeating: 0, count: 1 << 20)
    return pids.prefix(Int(count)).compactMap { pid in
      guard pid > 0, pid != own else { return nil }
      let launched = launch(pid, &buffer)
      guard let path = file(pid) ?? launched?.path.flatMap({ CLIInstallation.real($0) ?? $0 }) else { return nil }
      return RunningProgram(pid: pid, path: path, arguments: launched?.arguments, folder: workingFolder(pid))
    }
    #else
    guard let entries = try? FileManager.default.contentsOfDirectory(atPath: "/proc") else { return nil }
    func link(_ path: String) -> String? { try? FileManager.default.destinationOfSymbolicLink(atPath: path) }
    return entries.compactMap { entry in
      guard let pid = pid_t(entry), pid != own else { return nil }
      var path = link("/proc/\(entry)/exe")
      if let file = path, file.hasSuffix(" (deleted)") { path = String(file.dropLast(10)) }
      let arguments = FileManager.default.contents(atPath: "/proc/\(entry)/cmdline").map { data in
        data.split(separator: 0).map { String(decoding: $0, as: UTF8.self) }
      }
      // The kernel's own, or one that has ended.
      guard path != nil || arguments?.isEmpty == false else { return nil }
      return RunningProgram(pid: pid, path: path, arguments: arguments, folder: link("/proc/\(entry)/cwd"))
    }
    #endif
  }

  #if canImport(Darwin)
  private static func file(_ pid: Int32) -> String? {
    var buffer = [UInt8](repeating: 0, count: Int(MAXPATHLEN) * 4)
    let length = proc_pidpath(pid, &buffer, UInt32(buffer.count))
    return length > 0 ? String(decoding: buffer.prefix(Int(length)), as: UTF8.self) : nil
  }

  /// The file and arguments `pid` was started with; nil for another user's.
  private static func launch(_ pid: Int32, _ buffer: inout [UInt8]) -> (path: String?, arguments: [String])? {
    var name = [CTL_KERN, KERN_PROCARGS2, pid], size = buffer.count
    guard sysctl(&name, 3, &buffer, &size, nil, 0) == 0, size > 4 else { return nil }
    let count = Int(buffer.withUnsafeBytes { $0.loadUnaligned(as: Int32.self) })
    var at = 4
    func next() -> String {
      let start = at
      while at < size, buffer[at] != 0 { at += 1 }
      defer { at += 1 }
      return String(decoding: buffer[start..<min(at, size)], as: UTF8.self)
    }
    let path = next()
    while at < size, buffer[at] == 0 { at += 1 }
    var arguments: [String] = []
    while arguments.count < count, at < size { arguments.append(next()) }
    return (path.isEmpty ? nil : path, arguments)
  }

  private static func workingFolder(_ pid: Int32) -> String? {
    var info = proc_vnodepathinfo()
    let size = Int32(MemoryLayout<proc_vnodepathinfo>.size)
    guard proc_pidinfo(pid, PROC_PIDVNODEPATHINFO, 0, &info, size) == size else { return nil }
    return withUnsafeBytes(of: info.pvi_cdir.vip_path) { bytes in
      let path = String(decoding: bytes.prefix { $0 != 0 }, as: UTF8.self)
      return path.isEmpty ? nil : path
    }
  }
  #endif

  /// When `pid` started.
  static func started(_ pid: Int32) -> Date? {
    #if canImport(Darwin)
    var name = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid], info = kinfo_proc(), size = MemoryLayout<kinfo_proc>.stride
    guard sysctl(&name, 4, &info, &size, nil, 0) == 0, size > 0 else { return nil }
    return Date(timeIntervalSince1970: TimeInterval(info.kp_proc.p_un.__p_starttime.tv_sec))
    #else
    func read(_ path: String) -> String? { FileManager.default.contents(atPath: path).map { String(decoding: $0, as: UTF8.self) } }
    // The name, in parentheses, can hold spaces; the start comes 20th after it, in ticks since the machine started.
    guard let stat = read("/proc/\(pid)/stat"), let end = stat.lastIndex(of: ")"),
          let ticks = stat[stat.index(after: end)...].split(separator: " ").dropFirst(19).first.flatMap({ Double($0) }),
          let boot = read("/proc/stat")?.split(separator: "\n").first(where: { $0.hasPrefix("btime ") })?.dropFirst(6),
          let booted = Double(boot) else { return nil }
    return Date(timeIntervalSince1970: booted + ticks / Double(sysconf(Int32(_SC_CLK_TCK))))
    #endif
  }
}
