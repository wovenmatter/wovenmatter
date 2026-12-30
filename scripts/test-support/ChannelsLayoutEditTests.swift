import Foundation
import WovenProtocol

/// What the person does in the sidebar is made again on a layout that changed meanwhile, and
/// changes nothing else there.
@main
struct ChannelsLayoutEditTests {
    static func check(_ passed: @autoclosure () throws -> Bool, line: UInt = #line) throws {
        let passed = try passed()
        precondition(passed, "line \(line)")
    }

    static func main() throws {
        func channel(_ id: String, day: Double) -> ChannelSummary {
            ChannelSummary(id: id, name: id, machineID: "m", createdAt: Date(timeIntervalSince1970: day * 86_400), groupId: nil,
                           profileId: nil, profileName: nil, defaultProfile: true, modelStatus: nil)
        }
        let channels = [channel("a", day: 1), channel("b", day: 2), channel("c", day: 3), channel("d", day: 4)]
        let work = ChannelsLayout.Group(id: "work", name: "Work"), home = ChannelsLayout.Group(id: "home", name: "Home")
        let made = ChannelsLayout.Group(id: "made", name: "Made")
        func after(_ edits: ChannelsLayoutEdit..., on layout: ChannelsLayout) throws -> ChannelsLayout {
            var layout = layout
            for edit in edits { try edit.apply(to: &layout, channels: channels) }
            return layout
        }
        func gone(_ edits: ChannelsLayoutEdit..., on layout: ChannelsLayout) -> Bool {
            var layout = layout
            let before = layout
            do { for edit in edits { try edit.apply(to: &layout, channels: channels) } } catch {
                return error is ChannelsLayoutEdit.GroupGone && layout == before
            }
            return false
        }
        // As others left it since the sidebar read it: reordered, with a new group and a move.
        let latest = ChannelsLayout(groups: [home, work, made], order: ["d", "c", "b", "a"], groupOf: ["a": "work", "b": "work", "c": "made"])

        // Edits to groups leave the channels' order and the other groups.
        var expected = latest
        expected.groups[1].name = "Office"
        try check(try after(.renameGroup(id: "work", name: "Office"), on: latest) == expected)
        expected = latest
        expected.groups.append(.init(id: "new", name: "New"))
        expected.groupOf["d"] = "new"
        try check(try after(.createGroup(id: "new", name: "New"), .setGroup(channelID: "d", groupID: "new"), on: latest) == expected)
        expected = ChannelsLayout(groups: [home, made], order: latest.order, groupOf: ["c": "made"])
        try check(try after(.deleteGroup(id: "work"), on: latest) == expected)
        expected = latest
        expected.groupOf["a"] = nil
        try check(try after(.setGroup(channelID: "a", groupID: nil), on: latest) == expected)
        try check(try after(.placeGroup(id: "work", beside: "home", .before), on: latest).groups == [work, home, made])
        try check(try after(.stepGroup(id: "home", by: 1), on: latest).groups == [work, home, made])
        try check(try after(.stepGroup(id: "home", by: -1), on: latest) == latest)
        try check(try after(.placeGroup(id: "work", beside: "removed", .before), on: latest) == latest)

        // A group removed meanwhile is an error, and the channel keeps the one it is in.
        try check(gone(.setGroup(channelID: "a", groupID: "removed"), on: latest))
        try check(gone(.renameGroup(id: "removed", name: "Office"), on: latest))

        // Moving a channel moves only that one: the order it is made on is the latest.
        try check(try after(.stepChannel(id: "a", by: -1), on: latest).order == ["d", "a", "b", "c"])
        try check(try after(.stepChannel(id: "b", by: -1), on: latest) == latest)
        try check(try after(.placeChannel(id: "a", beside: "b", .before), on: latest).order == ["d", "a", "b", "c"])
        let dropped = try after(.setGroup(channelID: "d", groupID: "work"), .placeChannel(id: "d", beside: "b", .after), on: latest)
        try check(dropped.groupOf["d"] == "work" && dropped.groupOf["c"] == "made")
        try check(ChannelSidebarLayout(dropped, channels: channels).groups[1].rows.map(\.id) == ["b", "d", "a"])
        // Beside one that is in another group by now: neither its group nor the order changes.
        try check(try after(.placeChannel(id: "a", beside: "c", .before), on: latest) == latest)

        // Channels without a place come after those with one, oldest first; a group that is gone counts as none.
        let partial = ChannelsLayout(groups: [home], order: ["c"], groupOf: ["b": "removed", "d": "home"])
        let shown = ChannelSidebarLayout(partial, channels: channels.reversed())
        try check(shown.ungrouped.map(\.id) == ["c", "a", "b"] && shown.groups.map { $0.rows.map(\.id) } == [["d"]])
        print("Channel group edit checks passed")
    }
}
