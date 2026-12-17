import Foundation
import Testing
import WovenProtocol

/// A channel's icon is kept in the sidebar's layout by its identifier, and a
/// layout that gives none leaves every channel without one.
@Test
func channelsLayoutKeepsEachChannelsIcon() throws {
  let layout = ChannelsLayout(groups: [.init(id: "g1", name: "Work")], order: ["c1", "c2"], groupOf: ["c1": "g1"],
                              iconOf: ["c1": "rocket"])
  let decoded = try JSONDecoder().decode(ChannelsLayout.self, from: JSONEncoder().encode(layout))
  #expect(decoded == layout)
  #expect(decoded.iconOf["c2"] == nil)

  let without = try JSONDecoder().decode(ChannelsLayout.self, from: Data(#"{"groups": [], "order": ["c1"], "groupOf": {}}"#.utf8))
  #expect(without.iconOf.isEmpty)
}
