import Foundation
import WovenProtocol

/// What the sidebar's Recents lists: channel chats take their place among the chats, notes and apps.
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
                     _ notes: [WorkspaceNoteRecord] = [], apps: [WorkspaceNoteRecord] = [], limit: Int = 50) -> [String] {
            RecentItem.newest(conversations: chats, channelChats: channelChats, notes: notes, apps: apps, limit: limit).map(\.id)
        }

        // Newest first across all of them, a main chat and its threads each by their own last message.
        precondition(recents([chat("a", 5), chat("b", 1)], [channelChat("main", 2), channelChat("thread", 4, thread: 7)], [note("n", 3)])
            == ["conversation:a", "channel:thread", "note:n", "channel:main", "conversation:b"])
        // The limit counts them together, and what Recents leaves out takes no place in it.
        precondition(recents([chat("quiet", 9, quiet: true), chat("a", 5), chat("b", 1)],
                             [channelChat("empty", 8, hasMessages: false), channelChat("main", 4)], limit: 2)
            == ["conversation:a", "channel:main"])
        // Apps share the limit, by last edit or creation if never edited, regardless of pin order.
        let edited = WorkspaceNoteRecord(id: "edited", title: "", kind: .html, pinOrder: 0, createdAt: at(1), updatedAt: at(5))
        let created = WorkspaceNoteRecord(id: "created", title: "", kind: .html, pinOrder: 1, createdAt: at(3))
        precondition(recents([chat("a", 4)], [channelChat("main", 1)], [note("n", 2)], apps: [created, edited], limit: 4)
            == ["note:edited", "conversation:a", "note:created", "note:n"])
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
        func read(threads: [ChannelThread], of channelID: String, on machine: String, asked: Int) {
            var deleted = DeletedChannelThreads()
            lists.set(threads: threads, of: channelID, on: machine, asked: asked, known: [], deleted: &deleted)
        }
        func names(_ saved: [SavedChannel], ready: Bool = true) -> [String] {
            lists.channels(on: ["m"], ready: { _ in ready }, saved: saved).map(\.id)
        }
        precondition(names([savedChannel("c")]) == ["c"] && !lists.hasRead("m"))
        lists.set(channels: [channel("c"), channel("trashed")], on: "m", asked: lists.reads.ask())
        precondition(names([]) == ["c", "trashed"] && lists.hasRead("m"))
        let beforeDrop = lists.reads.ask()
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
        lists.set(channels: [channel("restored"), channel("c")], on: "m", asked: lists.reads.ask())
        precondition(names(changed) == ["restored", "c"] && lists.hasRead("m"))

        // A channel that moved has its new machine's threads: those saved, until that machine lists them.
        func pin(on machine: String) -> Bool? {
            summaries(threads: lists.threads(of: "c", on: machine).map { ["c": $0] } ?? [:]).last?.isPinned
        }
        read(threads: [thread(7, pinned: true)], of: "c", on: "m", asked: lists.reads.ask())
        precondition(pin(on: "m") == true && pin(on: "other") == false)
        read(threads: [thread(7, pinned: true)], of: "c", on: "other", asked: lists.reads.ask())
        precondition(pin(on: "other") == true)
        // Its old machine lets it go, and the threads it listed with it.
        lists.set(channels: [channel("restored")], on: "m", asked: lists.reads.ask())
        precondition(lists.threads(of: "c", on: "m") == nil && lists.threads(of: "c", on: "other") != nil)
        lists.drop("other")
        precondition(pin(on: "other") == false)

        // Threads asked for are missing until the channel's machine has listed them, wherever it moved.
        func missing(_ asked: Set<String>, saved machine: String) -> [String] {
            lists.missingThreads(of: asked) { lists.machineID(of: $0, saved: machine) }.map { "\($0.id) on \($0.machineID)" }
        }
        lists = ChannelLists()
        precondition(missing(["c"], saved: "m").isEmpty)
        lists.set(channels: [channel("c")], on: "m", asked: lists.reads.ask())
        precondition(missing([], saved: "m").isEmpty && missing(["c"], saved: "m") == ["c on m"])
        read(threads: [thread(7, pinned: true)], of: "c", on: "m", asked: lists.reads.ask())
        precondition(missing(["c"], saved: "m").isEmpty)
        // Both list it while it moves; it is on the one the library names, or the one left listing it.
        lists.set(channels: [channel("c", on: "other")], on: "other", asked: lists.reads.ask())
        precondition(missing(["c"], saved: "m").isEmpty && missing(["c"], saved: "other") == ["c on other"])
        lists.set(channels: [], on: "m", asked: lists.reads.ask())
        precondition(missing(["c"], saved: "m") == ["c on other"])
        // A trashed channel, which the library still names a machine for, is asked for nothing.
        lists.set(channels: [], on: "other", asked: lists.reads.ask())
        precondition(lists.machineID(of: "c", saved: "other") == "other" && missing(["c"], saved: "other").isEmpty)

        // A channel leaves a machine while its threads are read there: that answer is old once it is back,
        // and they are missing again though the reading had not ended.
        func relist(_ channels: [ChannelSummary]) { lists.set(channels: channels, on: "m", asked: lists.reads.ask()) }
        lists = ChannelLists()
        relist([channel("c"), channel("d")])
        lists.setTried(channel("c"))
        let beforeLeaving = lists.reads.ask(), other = lists.reads.ask()
        precondition(missing(["c"], saved: "m").isEmpty)
        relist([channel("d")])
        relist([channel("c"), channel("d")])
        read(threads: [thread(7, pinned: false)], of: "c", on: "m", asked: beforeLeaving)
        precondition(lists.threads(of: "c", on: "m") == nil && missing(["c"], saved: "m") == ["c on m"])
        read(threads: [thread(7, pinned: true)], of: "c", on: "m", asked: lists.reads.ask())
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
        lists.set(channels: [channel("c", on: "other")], on: "other", asked: lists.reads.ask())
        precondition(missing(["c"], saved: "other") == ["c on other"])
        lists.drop("m")
        relist([channel("c", name: "Renamed")])
        precondition(missing(["c"], saved: "m") == ["c on m"])

        // Which threads were deleted, from the lists of the channel's runtime and the library's chats. An
        // answer counts only when it was asked for after the last one of its list that did.
        var deleted = DeletedChannelThreads()
        var savedChats: [SavedChannelChat] = []
        func gone() -> [Int] { (1...9).filter { deleted.contains($0, in: "c") } }
        func ask() -> (asked: Int, known: Set<Int>) { (lists.reads.ask(), lists.known(in: "c", saved: savedChats, open: [])) }
        func answer(_ question: (asked: Int, known: Set<Int>), _ ids: [Int]) {
            lists.set(threads: ids.map { thread($0, pinned: false) }, of: "c", on: "m", asked: question.asked, known: question.known,
                      deleted: &deleted)
        }
        func library(_ asked: Int, _ ids: [Int]) {
            let answer = SavedChannels(channels: [savedChannel("c")], chats: [saved("main", "c")] + ids.map { saved("t\($0)", "c", thread: $0) })
            if let chats = lists.chats(answer, after: savedChats, asked: asked, deleted: &deleted) { savedChats = chats }
        }
        func inLibrary() -> [Int] { savedChats.filter { $0.kind == .thread }.map(\.conversationID) }
        func listed() -> [Int]? { lists.threads(of: "c", on: "m")?.map(\.conversationId) }
        func start() {
            lists = ChannelLists()
            deleted = DeletedChannelThreads()
            savedChats = []
            relist([channel("c")])
        }
        // One its runtime listed before, on this connection or an earlier one, and lists no more.
        start()
        answer(ask(), [7, 8])
        precondition(gone() == [] && listed() == [7, 8])
        let stale = ask()
        lists.drop("m")
        relist([channel("c")])
        answer(stale, [])
        precondition(gone() == [] && listed() == nil)
        answer(ask(), [8])
        precondition(gone() == [7] && listed() == [8])
        // Answered in the other order, the list asked for last stays, and the thread begun since is not deleted.
        let earlier = ask(), later = ask()
        answer(later, [8, 9])
        answer(earlier, [8])
        precondition(gone() == [7] && listed() == [8, 9])

        // The library is read twice around a thread's beginning, and the older answer comes last: it changes nothing.
        start()
        library(lists.reads.ask(), [8])
        let before = lists.reads.ask(), after = lists.reads.ask()
        library(after, [7, 8])
        library(before, [8])
        precondition(gone() == [] && inLibrary() == [7, 8])
        // Gone from a newer one, it was deleted; back in one newer still, or in its runtime's list, it is there.
        library(lists.reads.ask(), [8])
        precondition(gone() == [7])
        library(lists.reads.ask(), [7, 8])
        precondition(gone() == [])
        library(lists.reads.ask(), [8])
        answer(ask(), [7, 8])
        precondition(gone() == [])
        // The runtime listed it after the library was asked, so it is there.
        library(lists.reads.ask(), [7, 8])
        let behind = lists.reads.ask()
        answer(ask(), [7, 8])
        library(behind, [8])
        precondition(gone() == [])

        // Known only as saved, and deleted on another machine: the first list of its runtime tells, and
        // Recents, the channel list, search and the sender's link agree while the library still has it.
        start()
        library(lists.reads.ask(), [7, 8])
        answer(ask(), [8])
        library(lists.reads.ask(), [7, 8])
        precondition(gone() == [7] && inLibrary() == [7, 8])
        let recent = list.summaries(chats: savedChats, records: [chat("main", 3), chat("t7", 2), chat("t8", 1)], channels: [channel("c")],
                                    threads: [:], deleted: deleted)
        precondition(recent.map(\.sessionID) == ["main", "t8"] && listed() == [8])
        precondition(deleted.left(of: [thread(7, pinned: false), thread(8, pinned: false)], in: "c").map(\.conversationId) == [8])
        precondition(deleted.openableChat(channelID: "c", conversationID: 7, channels: [channel("c")], chats: savedChats) == nil)
        // One begun while the list is read is not deleted. One the person deleted stays so in a list asked for before.
        let reading = ask()
        library(lists.reads.ask(), [7, 8, 9])
        answer(reading, [8])
        precondition(gone() == [7])
        let beforeDeleting = ask()
        deleted.listed([], known: [8], in: "c", asked: lists.reads.ask(), by: .runtime)
        answer(beforeDeleting, [8, 9])
        precondition(gone() == [7, 8])

        // A channel list asked for before the channel went to Trash does not bring it back when it comes last.
        start()
        let beforeTrash = lists.reads.ask(), afterTrash = lists.reads.ask()
        lists.set(channels: [], on: "m", asked: afterTrash)
        lists.set(channels: [channel("c")], on: "m", asked: beforeTrash)
        precondition(names([savedChannel("c", trashed: true)]) == [])
        // Restored, it is back with the next one.
        relist([channel("c")])
        precondition(names([]) == ["c"])

        // A deleted thread leaves Recents and the Inbox, a search and what a message's sender opens at once,
        // while the library still holds it. The channel's other chats, and other channels' threads, stay.
        deleted = DeletedChannelThreads()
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
        deleted.listed([], known: [7], in: "other", asked: 1, by: .runtime)
        precondition(found() == [7, 8] && opens(7) == "thread" && summaries(deleted: deleted).count == 2)
        deleted.listed([], known: [7], in: "c", asked: 1, by: .runtime)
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
