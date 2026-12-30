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
        try searchChecks(channel, groups: [home, work])
        print("Channel group edit checks passed")
    }

    /// The Channels page's search keeps the sidebar's order and groups and shows only what matches.
    static func searchChecks(_ channel: (String, Double) -> ChannelSummary, groups: [ChannelsLayout.Group]) throws {
        let home = groups[0], work = groups[1]
        let layout = ChannelsLayout(groups: groups, order: ["Notes", "Eli", "Cleo", "Ada"], groupOf: ["Cleo": "work", "Ada": "home"])
        let channels = ChannelSidebarLayout.placed([channel("Ada", 1), channel("Cleo", 2), channel("Eli", 3), channel("Notes", 4)], by: layout)
        func thread(_ id: Int, _ title: String?) -> ChannelThread {
            ChannelThread(conversationId: id, parentConversationId: 1, forkedAt: nil, title: title,
                          createdAt: Date(timeIntervalSince1970: 0), isPinned: false)
        }
        let threads = ["Cleo": [thread(2, "Budget plan"), thread(3, "Trip notes")], "Eli": [thread(2, nil)]]
        let messages = ["Ada": "Sent the BUDGET", "Eli/2": "Résumé is ready"]
        func search(_ words: String) -> ChannelSearchResults {
            ChannelSearchResults(words, channels: channels, groups: ChannelSidebarLayout.groups(of: layout), threads: { threads[$0] ?? [] }) { channelID, conversationID in
                messages[conversationID.map { "\(channelID)/\($0)" } ?? channelID]
            }
        }
        // A channel by name, with a thread by title bringing the channel it is in; no other thread or group.
        let notes = search("notes")
        try check(notes.layout.ungrouped.map(\.id) == ["Notes"] && notes.layout.groups.map(\.id) == ["work"])
        try check(notes.threads.mapValues { $0.map(\.id) } == ["Cleo": [3]])
        // The last message counts too, in the groups' own order.
        let budget = search("budget")
        try check(budget.layout.rows.map(\.id) == ["Ada", "Cleo"] && budget.threads.mapValues { $0.map(\.id) } == ["Cleo": [2]])
        try check(search("résumé").threads.keys.sorted() == ["Eli"] && search("untitled").threads.keys.sorted() == ["Eli"])
        try check(search("nothing").isEmpty)
        // Moves are judged by the rows that show: "Eli" is between these two in the full order.
        let ungrouped = ChannelsLayout(order: ["Ada", "Eli", "Cleo"])
        let two = ChannelSearchResults("a", channels: ChannelSidebarLayout.placed([channel("Ada", 1), channel("Cleo a", 2), channel("Eli", 3)], by: ungrouped),
                                       groups: [], threads: { _ in [] }, lastMessage: { _, _ in nil }).layout
        try check(two.rows.map(\.id) == ["Ada", "Cleo a"])
        try check(!two.moves("Ada", beside: "Cleo a", .before) && two.moves("Ada", beside: "Cleo a", .after))
        let three = [home, ChannelsLayout.Group(id: "hidden", name: "Hidden"), work]
        try check(!budget.layout.movesGroup("home", beside: "work", .before) && budget.layout.movesGroup("home", beside: "work", .after))
        // Moving down passes the next one that shows, and every one between.
        func stepped(_ edit: ChannelsLayoutEdit?, _ layout: ChannelsLayout) throws -> ChannelsLayout {
            var layout = layout
            try edit?.apply(to: &layout, channels: [channel("Ada", 1), channel("Cleo a", 2), channel("Eli", 3)])
            return layout
        }
        let full = ChannelsLayout(groups: three, order: ["Ada", "Eli", "Cleo a"])
        try check(try stepped(two.step("Ada", by: 1), full).order == ["Eli", "Cleo a", "Ada"])
        try check(try stepped(budget.layout.stepGroup("home", by: 1), full).groups.map(\.id) == ["hidden", "work", "home"])
        try check(two.step("Ada", by: -1) == nil && budget.layout.stepGroup("work", by: 1) == nil)
        // The one it would pass went to a group meanwhile: the channel stays in its own list and place.
        var regrouped = full
        regrouped.groupOf["Cleo a"] = "work"
        try check(try stepped(two.step("Ada", by: 1), regrouped) == regrouped)
        // Spaces alone are no search.
        try check(ChannelSearchResults.words("  ") == nil && ChannelSearchResults.words(" plan ") == "plan")

        // A row and its card count the timers of the chats they stand for, and none of a deleted
        // thread that the library still holds.
        let saved = [("a", 1), ("a", 4), ("a", 7), ("b", 1), ("b", 4)].map { channel, conversation in
            SavedChannelChat(session: Session(id: "\(channel):\(conversation)", machineID: "m", runtime: .channels, title: "", folderID: nil,
                                              archived: false, goal: nil, createdAt: Date(timeIntervalSince1970: 0)),
                             channelID: channel, conversationID: conversation, kind: conversation == 1 ? .main : .thread, parentConversationID: nil)
        }
        func timed(_ thread: Int? = nil, all: Bool = false, besides shown: [ChannelThread] = [], deleted: Set<Int> = []) -> [String] {
            saved.withTimers(channelID: "a", conversationID: thread, includingThreads: all, besides: shown, isDeleted: deleted.contains).map(\.session.id)
        }
        let four = ChannelThread(conversationId: 4, parentConversationId: 1, forkedAt: nil, title: nil, createdAt: Date(timeIntervalSince1970: 0), isPinned: false)
        try check(timed() == ["a:1"] && timed(4) == ["a:4"] && timed(all: true) == ["a:1", "a:4", "a:7"])
        try check(timed(all: true, besides: [four]) == ["a:1", "a:7"])
        try check(timed(all: true, deleted: [4]) == ["a:1", "a:7"] && timed(4, deleted: [4]).isEmpty)
    }
}
