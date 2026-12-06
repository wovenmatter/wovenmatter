import Foundation
import Testing
import WovenProtocol

private func message(_ sequence: Int, _ text: String = "held") -> SessionItem {
  SessionItem(id: "item-\(sequence)", sessionID: "s", sequence: sequence, createdAt: Date(timeIntervalSince1970: 0),
              content: .assistantMessage(text: "\(text) \(sequence)"))
}

private func call(_ sequence: Int, abridged: Bool = false) -> SessionItem {
  SessionItem(id: "item-\(sequence)", sessionID: "s", sequence: sequence, createdAt: Date(timeIntervalSince1970: 0),
              content: .toolCall(abridged ? ToolCall(name: "Read", input: "", abridged: true)
                                          : ToolCall(name: "Read", input: "{}", output: "text")))
}

private func block(_ sequences: ClosedRange<Int>) -> SessionWorkBlock {
  SessionWorkBlock(id: "item-\(sequences.lowerBound)", sequence: sequences.lowerBound, start: nil,
                   firstAt: Date(timeIntervalSince1970: 0), lastAt: Date(timeIntervalSince1970: 0), steps: 1,
                   sequences: sequences)
}

private func page(_ sequences: ClosedRange<Int>, _ text: String = "held") -> SessionPage {
  SessionPage(items: sequences.map { message($0, text) }, start: sequences.lowerBound, end: sequences.upperBound)
}

/// A client that paged back keeps those items when a newer snapshot arrives,
/// and never holds a gap.
@Test func newerPageJoinsHeldItems() {
  let held = page(1...300)
  // The snapshot wins for what it covers, the older pages stay, with no duplicates.
  let joined = held.joined(withNewer: page(101...310, "snapshot"))
  #expect(joined.items.map(\.sequence) == Array(1...310))
  #expect(joined.start == 1 && joined.end == 310)
  #expect(joined.items[100].content == .assistantMessage(text: "snapshot 101"))
  #expect(joined.items[99].content == .assistantMessage(text: "held 100"))
  // A snapshot that does not reach the held items replaces them.
  #expect(held.joined(withNewer: page(400...600)) == page(400...600))
  // An empty page changes nothing, and is replaced by anything.
  #expect(held.joined(withNewer: SessionPage()) == held)
  #expect(SessionPage().joined(withNewer: held) == held)
}

/// What a client fetched whole stays whole when a newer page brings it
/// abridged or in a block again, since an item never changes.
@Test func wholeItemsOutliveAbridgedCopiesAndBlocks() {
  // An abridged call takes the whole copy held.
  let held = SessionPage(items: [message(1), call(2), message(3)], start: 1, end: 3)
  let newer = SessionPage(items: [message(1), call(2, abridged: true), message(3)], start: 1, end: 3)
  #expect(held.joined(withNewer: newer).items == held.items)
  // A block whose whole range is held as items gives way to them.
  let opened = SessionPage(items: [message(1), call(2), call(3), message(4)], start: 1, end: 4)
  let folded = SessionPage(items: [message(1), message(4), message(5)], work: [block(2...3)], start: 1, end: 5)
  let joined = opened.joined(withNewer: folded)
  #expect(joined.work.isEmpty && joined.items.map(\.sequence) == [1, 2, 3, 4, 5])
  // One the held page has a block over too stays a block.
  let half = SessionPage(items: [message(1), call(2), message(4)], work: [block(3...3)], start: 1, end: 4)
  #expect(half.joined(withNewer: folded).work == [block(2...3)])
  // So does one over calls held abridged, as a running turn's are.
  let running = SessionPage(items: [message(1), call(2, abridged: true), call(3)], start: 1, end: 3)
  let ended = SessionPage(items: [message(1), message(4), message(5)], work: [block(2...3)], start: 1, end: 5)
  let joinedEnded = running.joined(withNewer: ended)
  #expect(joinedEnded.work == [block(2...3)] && joinedEnded.items.map(\.sequence) == [1, 4, 5])
}

/// A newer page that starts within a turn has only that turn's part from
/// its start in its block: the held block of the turn, which reaches below
/// it, takes its place.
@Test func aHeldBlockReachingBelowANewerPageKeepsItsWholeTurn() {
  let held = SessionPage(items: [message(1), message(3), message(5)], work: [block(2...4)], start: 1, end: 5)
  // Named after its first item in the newer page, as the library names it.
  let cut = block(4...4)
  let newer = SessionPage(items: [message(3), message(5), message(6)], work: [cut], start: 3, end: 6)
  let joined = held.joined(withNewer: newer)
  #expect(joined.work == [block(2...4)])
  #expect(joined.items.map(\.sequence) == [1, 3, 5, 6] && joined.start == 1 && joined.end == 6)
  // A later turn's block within that turn's range (a call that finished
  // after the later turn's work) is that turn's own, and stays.
  let wide = SessionPage(items: [message(1), message(3), message(5), message(7), message(8)],
                         work: [block(2...9), block(6...6)], start: 1, end: 9)
  let later = SessionPage(items: [message(5), message(7), message(8), message(10)],
                          work: [block(6...6), block(9...9)], start: 5, end: 10)
  #expect(wide.joined(withNewer: later).work == [block(2...9), block(6...6)])
}

/// Opening a turn puts its range's whole items in place of the block, and
/// a block that overlaps that range is fetched with it.
@Test func openingABlockFetchesItsRangeAndAnyItOverlaps() {
  let folded = SessionPage(items: [message(1), message(5), message(9)], work: [block(2...4), block(3...7), block(8...8)],
                           start: 1, end: 9)
  #expect(folded.ranges(opening: [folded.work[0]]) == [2...7])
  #expect(folded.ranges(opening: [folded.work[2]]) == [8...8])
  let filled = folded.filling(2...7, with: [call(2), call(3), call(4), message(5), call(6), call(7)])
  #expect(filled.work == [block(8...8)])
  #expect(filled.items.map(\.sequence) == [1, 2, 3, 4, 5, 6, 7, 9])
  #expect(filled.start == 1 && filled.end == 9)
}
