import Foundation
import Testing
@testable import WovenServerCore
@testable import WovenServerKit

@Test func linesAreTheSameHoweverTheWritesAreCut() {
  let text = "first\n\n日本語 🧵 \"x\"\r\n" + String(repeating: "long ", count: 200) + "\nlast, unfinished"
  let bytes = Data(text.utf8)
  // By scalars, since "\r\n" is one Character.
  let lines = text.unicodeScalars.split(separator: "\n", omittingEmptySubsequences: false).dropLast().map { String($0) }
  #expect(lines.count == 4)
  for size in [1, 2, 3, 7, 64, 1000, bytes.count] {
    var splitter = LineSplitter()
    var read: [String] = []
    for start in stride(from: 0, to: bytes.count, by: size) { read += splitter.add(bytes[start..<min(start + size, bytes.count)]) }
    #expect(read == lines, "\(size) bytes at a time")
    #expect(String(decoding: splitter.partial, as: UTF8.self) == "last, unfinished")
    #expect(splitter.add(Data()) == [])
  }
}

@Test func anOutputPastTheLimitKeepsTheSameHoweverItStreams() {
  let line = "wärn: 🧵 something happened\n"
  let whole = String(repeating: line, count: 4 * ToolOutput.limit / line.unicodeScalars.count)
  let scalars = Array(whole.unicodeScalars)
  func text(_ range: Range<Int>) -> String {
    var view = String.UnicodeScalarView()
    view.append(contentsOf: scalars[range])
    return String(view)
  }
  let expected = ToolOutput.capped(whole)
  #expect(expected.contains("[\(scalars.count - 2 * ToolOutput.Kept.keep) characters left out]"))
  // It is cut as it streams and again as it is saved.
  #expect(expected.unicodeScalars.count <= ToolOutput.limit)
  #expect(ToolOutput.capped(expected) == expected)
  for size in [997, 50_000, ToolOutput.limit, 2 * ToolOutput.limit] {
    let first = ToolOutput.limit + 1
    var kept = ToolOutput.Kept(text(0..<first))
    for start in stride(from: first, to: scalars.count, by: size) { kept.append(text(start..<min(start + size, scalars.count))) }
    #expect(kept.text == expected, "\(size) at a time")
  }
}

/// A message of several megabytes, as an agent's image is, is read in time
/// in step with its size.
@Test func aLongLineIsReadOnce() {
  let chunk = Data(repeating: UInt8(ascii: "a"), count: 16 << 10)
  func time(_ chunks: Int) -> Duration {
    ContinuousClock().measure {
      var splitter = LineSplitter()
      for _ in 0..<chunks { _ = splitter.add(chunk) }
      #expect(splitter.add(Data("\n".utf8)).first?.utf8.count == chunks * chunk.count)
    }
  }
  _ = time(64)
  // Looking at the whole line again for each write takes seconds here.
  #expect(time(1024) < .seconds(1))
}
