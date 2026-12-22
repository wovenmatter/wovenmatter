#if canImport(Darwin)
import Darwin
import Foundation
import Testing
@testable import WovenServerKit

/// Each line comes back in a read of its own, which takes 16 KB: 20,000 kept
/// would be 320 MB. Measured in a process of its own, so what other tests
/// hold does not count.
@Test(.timeLimit(.minutes(1)))
func whatAnAgentWroteIsLetGoOnceRead() async {
  await #expect(processExitsWith: .success) {
    let child = try ChildProcess(executable: "/bin/cat", arguments: [], directory: NSTemporaryDirectory(), environment: [:], logFile: nil)
    let before = try #require(memoryInUse())
    var lines = child.lines.makeAsyncIterator()
    for number in 0..<20_000 {
      child.send("\(number)")
      let line = await lines.next()
      try #require(line == "\(number)")
    }
    let grown = try #require(memoryInUse()) - before
    await child.stop()
    #expect(grown < 160_000_000)
  }
}

private func memoryInUse() -> Int64? {
  var info = task_vm_info_data_t()
  var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
  let result = withUnsafeMutablePointer(to: &info) {
    $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
      task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
    }
  }
  return result == KERN_SUCCESS ? Int64(info.phys_footprint) : nil
}
#endif
