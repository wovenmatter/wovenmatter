import Foundation
import WovenProtocol

/// A channel's private card is answered over the connection it came by, or not at all.
@main
@MainActor
struct ChannelCardsTests {
    final class Link: ChannelCardLink {
        var isConnected = true
        var generation = 1
        var connectedMachineID: String?
        init(_ machineID: String) { connectedMachineID = machineID }
    }

    static func check(_ passed: Bool, line: UInt = #line) { precondition(passed, "line \(line)") }

    /// A main chat beside its thread is its own chat: its messages do not carry
    /// the thread's tabs, and a link in it opens beside it, not the thread.
    static func checkPanes() {
        let thread = ChannelTarget(machineID: "m", channelID: "c", conversationID: 7, showsThreadBesideMain: true)
        let main = ChannelTarget(machineID: "m", channelID: "c")
        check(thread.pane(7) == thread && thread.pane(nil) == main && main.pane(nil) == main)

        var panels = ChatPanelState()
        _ = panels.setChannel(thread, in: .primary)
        _ = panels.setChannel(thread.pane(7), in: .primary)
        check(panels.activeChannelTarget == thread)
        _ = panels.setChannel(thread.pane(nil), in: .primary)
        panels.presentAsset(beside: .primary)
        check(panels.activeChannelTarget == main && panels.assetPresented)
    }

    static func main() {
        checkPanes()
        func waiting(_ conversation: Int, _ prompts: String...) -> ChannelPrompts {
            ChannelPrompts(channelID: "c", conversationID: conversation, main: conversation == 1,
                           prompts: prompts.map { Prompt(id: $0, kind: .approval, text: "") })
        }
        let here = Link("here"), there = Link("there")
        var cards = ChannelCards<Link>()
        func target(_ prompt: String, _ conversation: Int? = nil, on machine: String?) -> Link? {
            cards.link(answering: prompt, channelID: "c", conversationID: conversation, on: machine)?.link
        }
        cards.opened([], on: "here", over: here)
        cards.opened([waiting(1, "main"), waiting(7, "thread")], on: "there", over: there)
        check(target("main", on: "there") === there && target("thread", 7, on: "there") === there)
        // Another chat's card, one unknown, and one of another channel.
        check(target("thread", on: "there") == nil && target("main", 7, on: "there") == nil && target("other", on: "there") == nil)
        check(cards.link(answering: "main", channelID: "d", conversationID: nil, on: "there") == nil)

        // The channel runs elsewhere by now, also where another card of it is open; or nobody says where.
        check(target("main", on: "here") == nil && target("main", on: nil) == nil && target("main", on: "gone") == nil)
        cards.changed(waiting(1, "asked here"), on: "here")
        check(target("main", on: "here") == nil && target("asked here", on: "here") === here)

        // The connection drops: no card, and none on the next one until its server says so.
        there.isConnected = false
        check(target("main", on: "there") == nil && cards.chats(of: "c", on: "there").isEmpty)
        there.isConnected = true
        there.generation = 2
        check(target("main", on: "there") == nil && cards.chats(of: "c", on: "there").isEmpty)
        cards.opened([waiting(7, "thread")], on: "there", over: there)
        check(target("main", on: "there") == nil && target("thread", 7, on: "there") === there)

        // Another machine answers at that address.
        there.connectedMachineID = "stranger"
        check(target("thread", 7, on: "there") == nil)
        there.connectedMachineID = "there"

        // Answered elsewhere, then the machine is removed.
        cards.changed(waiting(7), on: "there")
        check(target("thread", 7, on: "there") == nil)
        cards.forget("here")
        check(target("asked here", on: "here") == nil)
        print("Channel card tests passed.")
    }
}
