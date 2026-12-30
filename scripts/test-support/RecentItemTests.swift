import Foundation
import WovenProtocol

/// What the sidebar's Recents lists: channel chats take their place among the chats and notes.
@main
struct RecentItemTests {
    static func main() {
        func at(_ minute: Int) -> Date { Date(timeIntervalSince1970: Double(minute) * 60) }
        func chat(_ id: String, _ minute: Int, quiet: Bool = false) -> WorkspaceConversationRecord {
            WorkspaceConversationRecord(id: id, machineID: "m", runtime: .codex, runtimeName: "Codex", title: id,
                                        listedUnread: false, lastMessageAt: at(minute), pinOrder: 0, isArchived: false,
                                        activity: .idle, isQuiet: quiet)
        }
        func channelChat(_ id: String, _ minute: Int, thread: Int? = nil, hasMessages: Bool = true,
                         settled: Bool = false) -> ChannelChatSummary {
            ChannelChatSummary(sessionID: id, target: ChannelTarget(machineID: "m", channelID: "c", conversationID: thread),
                               kind: thread == nil ? .main : .thread, title: id, channelName: "c", preview: nil,
                               lastActivityAt: at(minute), unread: false, hasMessages: hasMessages, isPinned: false,
                               settledOrder: settled ? "1" : nil, inboxPinOrder: 0)
        }
        func note(_ id: String, _ minute: Int) -> WorkspaceNoteRecord {
            WorkspaceNoteRecord(id: id, title: id, kind: .note, pinOrder: 0, updatedAt: at(minute))
        }
        func recents(_ chats: [WorkspaceConversationRecord], _ channelChats: [ChannelChatSummary],
                     _ notes: [WorkspaceNoteRecord] = [], limit: Int = 50) -> [String] {
            RecentItem.newest(conversations: chats, channelChats: channelChats, notes: notes, limit: limit).map(\.id)
        }

        // Newest first across all of them, a main chat and its threads each by their own last message.
        precondition(recents([chat("a", 5), chat("b", 1)], [channelChat("main", 2), channelChat("thread", 4, thread: 7)], [note("n", 3)])
            == ["conversation:a", "channel:thread", "note:n", "channel:main", "conversation:b"])
        // The limit counts them together, and what Recents leaves out takes no place in it.
        precondition(recents([chat("quiet", 9, quiet: true), chat("a", 5), chat("b", 1)],
                             [channelChat("empty", 8, hasMessages: false), channelChat("main", 4)], limit: 2)
            == ["conversation:a", "channel:main"])
        // A settled channel chat stays, as a settled chat does.
        precondition(recents([], [channelChat("main", 1, settled: true)]) == ["channel:main"])

        func channel(_ id: String, name: String? = nil, on machine: String = "m") -> ChannelSummary {
            ChannelSummary(id: id, name: name ?? id, machineID: machine, createdAt: at(0), profileId: nil, profileName: nil,
                           defaultProfile: false, modelStatus: nil)
        }
        func saved(_ id: String, _ channelID: String, thread: Int? = nil) -> SavedChannelChat {
            SavedChannelChat(session: Session(id: id, machineID: "m", runtime: .channels, title: id, folderID: nil, archived: false,
                                              goal: nil, createdAt: at(0), lastActivityAt: at(0)),
                             channelID: channelID, conversationID: thread ?? 1, kind: thread == nil ? .main : .thread,
                             parentConversationID: nil)
        }
        func thread(_ id: Int, pinned: Bool) -> ChannelThread {
            ChannelThread(conversationId: id, parentConversationId: nil, forkedAt: nil, title: nil, createdAt: at(0), isPinned: pinned)
        }
        var list = ChannelChatList()
        let kept = [saved("main", "c"), saved("thread", "c", thread: 7)]
        // A deleted channel's chats, which the library still holds, take no place in Recents.
        let shown = list.summaries(chats: [saved("gone", "deleted")] + kept, records: [chat("gone", 9), chat("main", 2), chat("thread", 1)],
                                   channels: [channel("c", name: "Cleo")], threads: [:], deleted: DeletedChannelThreads())
        precondition(shown.map(\.sessionID) == ["main", "thread"] && shown.map(\.title) == ["Cleo", "thread"])
        precondition(recents([chat("a", 0)], shown, limit: 3) == ["channel:main", "channel:thread", "conversation:a"])

        // Asked again with nothing changed, the list is the one already made; a change makes it again.
        func summaries(name: String = "Cleo", threads: [String: [ChannelThread]] = [:],
                       deleted: DeletedChannelThreads = DeletedChannelThreads()) -> [ChannelChatSummary] {
            list.summaries(chats: kept, records: [chat("main", 2), chat("thread", 1)], channels: [channel("c", name: name)], threads: threads,
                           deleted: deleted)
        }
        func storage(_ values: [ChannelChatSummary]) -> UnsafeRawPointer? { values.withUnsafeBytes(\.baseAddress) }
        let first = summaries()
        precondition(storage(summaries()) == storage(first))
        precondition(summaries(name: "Renamed").map(\.channelName) == ["Renamed", "Renamed"])
        // A thread's pin is the one its channel's runtime lists, before the library has it.
        precondition(summaries().last?.isPinned == false)
        precondition(summaries(threads: ["c": [thread(7, pinned: true)]]).last?.isPinned == true)

        // A machine's lists count until it disconnects; then what is saved does, until it has answered again.
        func savedChannel(_ id: String, trashed: Bool = false) -> SavedChannel {
            SavedChannel(id: id, hostMachineID: "m", name: id, trashed: trashed, createdAt: at(0))
        }
        var lists = ChannelLists()
        var readings = 0
        func read(threads: [ChannelThread], of channelID: String, on machine: String, asked: Int) {
            readings += 1
            _ = lists.set(threads: threads, of: channelID, on: machine, asked: asked, reading: readings, known: [])
        }
        func names(_ saved: [SavedChannel], ready: Bool = true) -> [String] {
            lists.channels(on: ["m"], ready: { _ in ready }, saved: saved).map(\.id)
        }
        precondition(names([savedChannel("c")]) == ["c"] && !lists.hasRead("m"))
        lists.set(channels: [channel("c"), channel("trashed")], on: "m", asked: lists.asking("m"))
        precondition(names([]) == ["c", "trashed"] && lists.hasRead("m"))
        let beforeDrop = lists.asking("m")
        lists.drop("m")
        // Not read until it has answered anew: a channel not saved yet may be missing, and none is the first.
        precondition(!lists.hasRead("m"))
        // Away, one channel was restored and another trashed. No row drops out while its list is read again.
        let changed = [savedChannel("c"), savedChannel("restored"), savedChannel("trashed", trashed: true)]
        precondition(names(changed, ready: false) == ["c", "restored"] && names(changed) == ["c", "restored"])
        // An answer to what was asked before counts no more.
        lists.set(channels: [channel("trashed")], on: "m", asked: beforeDrop)
        read(threads: [thread(7, pinned: true)], of: "c", on: "m", asked: beforeDrop)
        precondition(!lists.hasRead("m") && lists.threads(of: "c", on: "m") == nil)
        lists.set(channels: [channel("restored"), channel("c")], on: "m", asked: lists.asking("m"))
        precondition(names(changed) == ["restored", "c"] && lists.hasRead("m"))

        // A channel that moved has its new machine's threads: those saved, until that machine lists them.
        func pin(on machine: String) -> Bool? {
            summaries(threads: lists.threads(of: "c", on: machine).map { ["c": $0] } ?? [:]).last?.isPinned
        }
        read(threads: [thread(7, pinned: true)], of: "c", on: "m", asked: lists.asking(threadsOf: "c", on: "m"))
        precondition(pin(on: "m") == true && pin(on: "other") == false)
        read(threads: [thread(7, pinned: true)], of: "c", on: "other", asked: lists.asking(threadsOf: "c", on: "other"))
        precondition(pin(on: "other") == true)
        // Its old machine lets it go, and the threads it listed with it.
        lists.set(channels: [channel("restored")], on: "m", asked: lists.asking("m"))
        precondition(lists.threads(of: "c", on: "m") == nil && lists.threads(of: "c", on: "other") != nil)
        lists.drop("other")
        precondition(pin(on: "other") == false)

        // Threads asked for are missing until the channel's machine has listed them, wherever it moved.
        func missing(_ asked: Set<String>, saved machine: String) -> [String] {
            lists.missingThreads(of: asked) { lists.machineID(of: $0, saved: machine) }.map { "\($0.id) on \($0.machineID)" }
        }
        lists = ChannelLists()
        precondition(missing(["c"], saved: "m").isEmpty)
        lists.set(channels: [channel("c")], on: "m", asked: lists.asking("m"))
        precondition(missing([], saved: "m").isEmpty && missing(["c"], saved: "m") == ["c on m"])
        read(threads: [thread(7, pinned: true)], of: "c", on: "m", asked: lists.asking(threadsOf: "c", on: "m"))
        precondition(missing(["c"], saved: "m").isEmpty)
        // Both list it while it moves; it is on the one the library names, or the one left listing it.
        lists.set(channels: [channel("c", on: "other")], on: "other", asked: lists.asking("other"))
        precondition(missing(["c"], saved: "m").isEmpty && missing(["c"], saved: "other") == ["c on other"])
        lists.set(channels: [], on: "m", asked: lists.asking("m"))
        precondition(missing(["c"], saved: "m") == ["c on other"])
        // A trashed channel, which the library still names a machine for, is asked for nothing.
        lists.set(channels: [], on: "other", asked: lists.asking("other"))
        precondition(lists.machineID(of: "c", saved: "other") == "other" && missing(["c"], saved: "other").isEmpty)

        // A channel leaves a machine while its threads are read there: that answer is old once it is back,
        // and they are missing again though the reading had not ended.
        func relist(_ channels: [ChannelSummary]) { lists.set(channels: channels, on: "m", asked: lists.asking("m")) }
        lists = ChannelLists()
        relist([channel("c"), channel("d")])
        lists.setTried(channel("c"))
        let beforeLeaving = lists.asking(threadsOf: "c", on: "m"), other = lists.asking(threadsOf: "d", on: "m")
        precondition(missing(["c"], saved: "m").isEmpty)
        relist([channel("d")])
        relist([channel("c"), channel("d")])
        read(threads: [thread(7, pinned: false)], of: "c", on: "m", asked: beforeLeaving)
        precondition(lists.threads(of: "c", on: "m") == nil && missing(["c"], saved: "m") == ["c on m"])
        read(threads: [thread(7, pinned: true)], of: "c", on: "m", asked: lists.asking(threadsOf: "c", on: "m"))
        precondition(lists.threads(of: "c", on: "m")?.first?.isPinned == true)
        // One that stayed keeps its answer.
        read(threads: [], of: "d", on: "m", asked: other)
        precondition(lists.threads(of: "d", on: "m") == [])

        // Refused threads are not asked for again at a change to another channel, only at one to theirs,
        // on another machine, or once their machine is back.
        lists = ChannelLists()
        relist([channel("c")])
        lists.setTried(channel("c"))
        relist([channel("c"), channel("d")])
        precondition(missing(["c"], saved: "m").isEmpty)
        relist([channel("c", name: "Renamed")])
        precondition(missing(["c"], saved: "m") == ["c on m"])
        // A refusal of what was asked before that change says nothing about it.
        lists.setTried(channel("c"))
        precondition(missing(["c"], saved: "m") == ["c on m"])
        lists.setTried(channel("c", name: "Renamed"))
        precondition(missing(["c"], saved: "m").isEmpty)
        lists.set(channels: [channel("c", on: "other")], on: "other", asked: lists.asking("other"))
        precondition(missing(["c"], saved: "other") == ["c on other"])
        lists.drop("m")
        relist([channel("c", name: "Renamed")])
        precondition(missing(["c"], saved: "m") == ["c on m"])

        // A thread its runtime listed before, on this connection or an earlier one, and lists no more was deleted.
        func ask() -> (asked: Int, reading: Int, known: Set<Int>) {
            readings += 1
            return (lists.asking(threadsOf: "c", on: "m"), readings, lists.lastThreads(of: "c"))
        }
        func answer(_ question: (asked: Int, reading: Int, known: Set<Int>), _ ids: [Int]) -> Set<Int> {
            lists.set(threads: ids.map { thread($0, pinned: false) }, of: "c", on: "m", asked: question.asked,
                      reading: question.reading, known: question.known)
        }
        func listed() -> [Int]? { lists.threads(of: "c", on: "m")?.map(\.conversationId) }
        lists = ChannelLists()
        relist([channel("c")])
        precondition(answer(ask(), [7, 8]).isEmpty && listed() == [7, 8])
        let stale = ask()
        lists.drop("m")
        relist([channel("c")])
        // An answer from the earlier connection tells nothing; the one on this connection does.
        precondition(answer(stale, []).isEmpty && listed() == nil)
        precondition(answer(ask(), [8]) == [7] && listed() == [8])
        // Answered in the other order, the list asked for last stays, and the thread begun since is not deleted.
        let earlier = ask(), later = ask()
        precondition(answer(later, [8, 9]).isEmpty && answer(earlier, [8]).isEmpty && listed() == [8, 9])

        // A deleted thread leaves Recents and the Inbox, a search and what a message's sender opens at once,
        // while the library still holds it. The channel's other chats, and other channels' threads, stay.
        var deleted = DeletedChannelThreads()
        let threads = [thread(7, pinned: false), thread(8, pinned: false)]
        func found() -> [Int] {
            ChannelSearchResults("untitled", channels: [channel("c")], groups: []) { deleted.left(of: threads, in: $0) } lastMessage: { _, _ in nil }
                .threads["c"]?.map(\.conversationId).sorted() ?? []
        }
        func opens(_ id: Int?, in channelID: String = "c") -> String? {
            deleted.openableChat(channelID: channelID, conversationID: id, channels: [channel("c")],
                                 chats: kept + [saved("trashed", "gone", thread: 7)])?.session.id
        }
        precondition(found() == [7, 8] && opens(7) == "thread" && opens(1) == "main" && opens(nil) == nil && opens(7, in: "gone") == nil)
        deleted.insert([7], in: "other")
        precondition(found() == [7, 8] && opens(7) == "thread" && summaries(deleted: deleted).count == 2)
        deleted.insert([7], in: "c")
        precondition(found() == [8] && opens(7) == nil && opens(1) == "main")
        precondition(summaries(deleted: deleted).map(\.sessionID) == ["main"])
        precondition(deleted.contains(ChannelTarget(machineID: "m", channelID: "c", conversationID: 7))
            && !deleted.contains(ChannelTarget(machineID: "m", channelID: "c")))

        // The row of the open chat stays selected beside the main chat, and once its channel moved.
        let row = ChannelTarget(machineID: "m", channelID: "c", conversationID: 7)
        precondition(ChannelTarget(machineID: "m", channelID: "c", conversationID: 7, showsThreadBesideMain: true).isSameChat(as: row))
        precondition(ChannelTarget(machineID: "other", channelID: "c", conversationID: 7).isSameChat(as: row))
        precondition(!ChannelTarget(machineID: "m", channelID: "c").isSameChat(as: row))
        precondition(!ChannelTarget(machineID: "m", channelID: "d", conversationID: 7).isSameChat(as: row))
        print("Recents tests passed.")
    }
}
