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
  // The most a command waits for a pipe left open: none was.
  #expect(fastest < .milliseconds(50))
}

@Test
func aCommandKeepsAllItWroteJustBeforeItsEnd() async {
  let lines = Mutex<[String]>([])
  let result = await ChildProcess.run("/bin/sh", ["-c", "i=0; while [ $i -lt 5000 ]; do echo line $i; i=$((i+1)); done; exit 3"]) { line in
    lines.withLock { $0.append(line) }
  }
  #expect(result.status == 3)
  #expect(result.output.hasSuffix("line 4999\n"))
  #expect(lines.withLock { $0 } == (0..<5000).map { "line \($0)" })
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
