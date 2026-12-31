import Foundation
import Testing
import WovenProtocol
@testable import WovenServerKit

/// The library keeps a goal's lines as a session's notices, from the goal, so a pause is not taken for a stop.
@Test func aGoalsLinesAreSavedAsNoticesFromIt() throws {
  let push = try Wire.decoder.decode(MirrorChannel.self, from: Data("""
    {"channel": {"id": "b1", "name": "Ada", "deleted": false, "createdAt": "2026-11-01T10:00:00.000Z"},
     "conversations": [{"conversationId": 1, "kind": "main", "createdAt": "2026-11-01T10:00:00.000Z"}],
     "items": [
       {"key": "3", "conversationId": 1, "createdAt": 1000, "kind": "goalPaused", "text": "Stopped working toward the goal.",
        "from": {"name": "Goal", "source": "goal"}},
       {"key": "4", "conversationId": 1, "createdAt": 2000, "kind": "goalMet", "text": "Goal met: The build passes.",
        "from": {"name": "Goal", "source": "goal"}},
       {"key": "5", "conversationId": 1, "createdAt": 3000, "kind": "stopped"}],
     "upTo": 5}
    """.utf8))
  let items = ChannelsMirrorMapping.channel(push, host: "studio").items
  #expect(items.map(\.content) == [
    .notice(Notice(kind: .interrupted, text: "Stopped working toward the goal.")),
    .notice(Notice(kind: .goalMet, text: "Goal met: The build passes.")),
    .notice(Notice(kind: .interrupted, text: "Stopped.")),
  ])
  #expect(items.map(\.author?.source) == [.goal, .goal, nil])
}
