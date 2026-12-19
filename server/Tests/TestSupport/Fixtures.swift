import Foundation

/// One private root per test process. Servers can still be winding down when
/// a test returns, so keep their databases together until the runner exits.
public let testDirectory: URL = {
  let files = FileManager.default
  // Foundation on macOS can ignore TMPDIR. The validation script supplies a
  // parent it owns so it can also clean up after a crashed test executable.
  let parent = ProcessInfo.processInfo.environment["WOVEN_TEST_PARENT"]
    .map { URL(fileURLWithPath: $0, isDirectory: true) } ?? files.temporaryDirectory
  let root = parent.appendingPathComponent("woven-tests-\(UUID())", isDirectory: true)
  do {
    try files.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
  } catch {
    fatalError("Cannot create test directory: \(error)")
  }
  // Also cover developers invoking swift test directly. Never delete the
  // parent or a directory supplied by a caller.
  atexit {
    try? FileManager.default.removeItem(at: testDirectory)
  }
  return root
}()
