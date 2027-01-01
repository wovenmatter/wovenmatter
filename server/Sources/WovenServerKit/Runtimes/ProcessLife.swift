import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

/// Whether a process, or for a negative number anything in that process
/// group, still runs. On Linux one that has ended stays, as a zombie, until its parent asks
/// how it ended, which the first process of a container may never do. Those
/// run nothing, and `kill` can't tell them from others, so `/proc` is read.
/// What can't be told counts as running. `claude-use.mjs` in
/// `default-agent/src` and `use.ts` in `channels/src/claude` do the same.
enum ProcessLife {
  #if os(Linux)
  static let processes: String? = "/proc"
  #else
  static let processes: String? = nil
  #endif

  static func runs(_ holder: Int32, in processes: String? = processes) -> Bool {
    guard kill(holder, 0) == 0 || errno != ESRCH else { return false }
    guard let processes else { return true }
    // Twice: one can start another, and end, while the list is read.
    return isListed(holder, processes) || isListed(holder, processes)
  }

  private static func isListed(_ holder: Int32, _ processes: String) -> Bool {
    // Where other users' processes are hidden, what is missing from the list says nothing.
    guard case .text = read(processes + "/1/stat") else { return true }
    var ids = ["\(holder)"]
    if holder < 0 {
      guard let names = try? FileManager.default.contentsOfDirectory(atPath: processes) else { return true }
      ids = names.filter { $0.allSatisfy(\.isNumber) }
    }
    var ended = false
    for id in ids {
      let stat: String
      switch read("\(processes)/\(id)/stat") {
      case .text(let text): stat = text
      case .gone: continue
      case .unread: return true
      }
      // After the name, in parentheses, which can hold anything: its state, its parent and its group.
      guard let name = stat.lastIndex(of: ")") else { return true }
      let fields = stat[stat.index(after: name)...].split(separator: " ")
      guard fields.count > 2, let group = Int32(fields[2]) else { return true }
      if holder < 0, group != -holder { continue }
      // A program's first thread can end, and look like this, while its others go on.
      guard ["Z", "X", "x"].contains(fields[0]),
            (try? FileManager.default.contentsOfDirectory(atPath: "\(processes)/\(id)/task"))?.count == 1 else { return true }
      ended = true
    }
    return !ended
  }

  private enum Read { case text(String), gone, unread }

  private static func read(_ path: String) -> Read {
    let file = open(path, O_RDONLY | O_CLOEXEC)
    guard file >= 0 else { return errno == ENOENT || errno == ESRCH ? .gone : .unread }
    defer { close(file) }
    var bytes = [UInt8](repeating: 0, count: 4096)
    #if canImport(Darwin)
    let count = Darwin.read(file, &bytes, bytes.count)
    #elseif canImport(Glibc)
    let count = Glibc.read(file, &bytes, bytes.count)
    #else
    let count = Musl.read(file, &bytes, bytes.count)
    #endif
    if count < 0 { return errno == ESRCH ? .gone : .unread }
    return .text(String(decoding: bytes.prefix(count), as: UTF8.self))
  }
}
