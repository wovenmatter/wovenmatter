import Foundation
import Synchronization
import Testing
@testable import WovenServerKit

@Test
func aCommandReturnsOnceItsOutputIsRead() async {
  let clock = ContinuousClock()
  var fastest = Duration.seconds(60)
  for _ in 0..<20 {
    let start = clock.now
    let result = await ChildProcess.run("/bin/sh", ["-c", "echo out; echo err >&2"], mergeErrors: false)
    fastest = min(fastest, clock.now - start)
    #expect(result.status == 0 && result.output == "out\n" && result.errors == "err\n")
  }
  #if canImport(Darwin)
  // The most a command waits for a pipe left open: none was. On Linux
  // Foundation does not always report a pipe's end, so it may wait there.
  #expect(fastest < .milliseconds(50))
  #endif
}

@Test
func aCommandKeepsAllItWroteJustBeforeItsEnd() async {
  let lines = Mutex<[String]>([])
  // Under 8 KB, the most Foundation is sure to read on Linux once a command has ended.
  let result = await ChildProcess.run("/bin/sh", ["-c", "i=0; while [ $i -lt 800 ]; do echo line $i; i=$((i+1)); done; exit 3"]) { line in
    lines.withLock { $0.append(line) }
  }
  #expect(result.status == 3)
  #expect(result.output.hasSuffix("line 799\n"))
  #expect(lines.withLock { $0 } == (0..<800).map { "line \($0)" })
}

@Test
func aProcessACommandLeavesBehindDoesNotHoldItUp() async {
  let start = ContinuousClock.now
  // The process keeps only the command's output open: on Linux Foundation
  // sees a command's end through a socket that whatever it starts inherits.
  let result = await ChildProcess.run("/bin/bash", ["-c", """
    (for fd in /dev/fd/*; do fd=${fd##*/}; [ "$fd" -gt 2 ] && eval "exec $fd>&-"; done; exec sleep 20) &
    echo started
    """])
  #expect(result.status == 0 && result.output == "started\n")
  #expect(ContinuousClock.now - start < .seconds(10))
}
