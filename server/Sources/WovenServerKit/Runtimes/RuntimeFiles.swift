import Foundation

/// Capture the actual launch targets, including npm shims' package manifests.
/// No CLI invocation, sign-in check or registry access on the message path.
struct RuntimeFiles: Equatable, Sendable {
  private struct File: Equatable, Sendable {
    let path: String
    let inode: UInt64?
    let modified: Date?
    let size: UInt64?

    init(_ url: URL) {
      path = url.path
      let attributes = try? FileManager.default.attributesOfItem(atPath: path)
      inode = attributes?[.systemFileNumber] as? UInt64
      modified = attributes?[.modificationDate] as? Date
      size = attributes?[.size] as? UInt64
    }
  }

  private let files: [File]

  init(_ paths: [String]) {
    files = paths.flatMap { path -> [File] in
      let target = URL(fileURLWithPath: path).resolvingSymlinksInPath()
      let folder = target.deletingLastPathComponent()
      return [File(target), File(folder.appendingPathComponent("package.json")),
              File(folder.deletingLastPathComponent().appendingPathComponent("package.json"))]
    }
  }
}

/// Background commands can outlive their tool call. Remember the helpers
/// present at startup (CLI, MCP bridges) and defer retirement while any
/// additional descendants remain. Inspect only process IDs, never arguments.
struct RuntimeChildren: Sendable {
  let pid: Int32
  let initial: Set<Int32>?

  init(_ pid: Int32) async {
    self.pid = pid
    initial = await Self.children(pid)
  }

  func idle() async -> Bool {
    guard let initial, let now = await Self.children(pid) else { return false }
    return now.isSubset(of: initial)
  }

  private static func children(_ pid: Int32) async -> Set<Int32>? {
    let result = await ChildProcess.run("/bin/ps", ["-A", "-o", "pid=,ppid=,pgid="], timeout: .seconds(3))
    guard result.status == 0, result.output.utf8.count < 65536 else { return nil }
    return children(pid, in: result.output)
  }

  static func children(_ pid: Int32, in listing: String) -> Set<Int32>? {
    var byParent: [Int32: [Int32]] = [:]
    for line in listing.split(separator: "\n") {
      let pair = line.split(whereSeparator: \.isWhitespace).compactMap { Int32($0) }
      guard pair.count == 3 else { return nil }
      // An orphan can remain in the process group that stop() signals.
      if pair[2] == pid, pair[0] != pid { byParent[pid, default: []].append(pair[0]) }
      byParent[pair[1], default: []].append(pair[0])
    }
    guard byParent.values.contains(where: { $0.contains(pid) }) else { return nil }
    var stack = [pid], found = Set<Int32>()
    while let next = stack.popLast() {
      for child in byParent[next] ?? [] where found.insert(child).inserted { stack.append(child) }
    }
    return found
  }
}
