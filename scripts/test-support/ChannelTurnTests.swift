import Foundation
import WovenProtocol

/// Exercise the same projection on the live stream, a reopened chat and the library's copy.
@main
struct ChannelTurnTests {
    static func main() throws {
        let input = #"{"id":1,"conversationId":4,"role":"user","text":"Check","createdAt":1000}"#
        let first = #"{"id":2,"conversationId":4,"role":"assistant","text":"One","createdAt":2000,"commentary":true}"#
        let second = #"{"id":4,"conversationId":4,"role":"assistant","text":"Two","createdAt":3000,"commentary":true}"#
        let answer = #"{"id":6,"conversationId":4,"role":"assistant","text":"Done","createdAt":8000}"#
        func state(_ entries: [String], running: Bool) throws -> ChannelConversationState {
            let json = """
            {"channelId":"a","conversationId":4,"mainConversationId":1,"entries":[\(entries.joined(separator: ","))],"running":\(running)}
            """
            let snapshot = try JSONDecoder().decode(ChannelsWire.ConversationSnapshot.self, from: Data(json.utf8))
            return ChannelConversationState(snapshot: snapshot, pending: [])
        }
        var chat = try state([input], running: true)
        func rows() -> [ChannelTurn] {
            ChannelTurn.rows(chat.entries, running: chat.running, streaming: chat.streaming, startedAt: chat.startedAt)
        }
        func receive(_ json: String) throws {
            chat.apply(.entry(try JSONDecoder().decode(ChannelsWire.DisplayEntry.self, from: Data(json.utf8))))
        }
        precondition(rows().count == 2 && rows()[1].isRunning && rows()[1].liveText(expanded: false) == nil)
        try receive(first)
        chat.apply(.assistantStart(text: ""))
        precondition(rows()[1].liveText(expanded: false) == "One")
        chat.apply(.delta(text: "Tw"))
        precondition(rows()[1].liveText(expanded: false) == "Tw")
        try receive(second)
        precondition(rows().count == 2 && rows()[1].liveText(expanded: false) == "Two")
        precondition(rows()[1].liveText(expanded: true) == nil)
        let running = rows()[1]
        chat = try state([input, first, second], running: true)
        precondition(rows()[1].startedAt == running.startedAt && rows()[1].liveText(expanded: false) == "Two")
        try receive(answer)
        precondition(rows().count == 2 && !rows()[1].isRunning)
        chat.apply(.run(started: false))
        func checkAnswer() {
            let turns = rows()
            precondition(turns.count == 2 && turns[0].messages[0].isUser)
            let reply = turns[1]
            precondition(!reply.isRunning && reply.id != running.id && reply.liveText(expanded: false) == nil)
            precondition(reply.commentary.map(\.text) == ["One", "Two"] && reply.messages.map(\.text) == ["Done"])
            precondition(reply.messages[0].createdAt.timeIntervalSince(reply.startedAt!) == 7)
        }
        checkAnswer()
        chat = try state([input, first, second, answer], running: false)
        checkAnswer()

        chat = try state([input, first], running: true)
        try receive(#"{"id":3,"conversationId":4,"role":"user","text":"One more thing","createdAt":2400}"#)
        try receive(second)
        precondition(rows().count == 3 && rows()[2].startedAt == running.startedAt)
        try receive(#"{"id":6,"conversationId":4,"role":"assistant","text":"","createdAt":8000,"error":"Please sign in","issue":"signIn"}"#)
        chat.apply(.run(started: false))
        precondition(rows()[2].messages[0].needsSignIn && rows()[2].commentary.count == 2)
        try receive(#"{"id":7,"conversationId":4,"role":"user","text":"Try again","createdAt":9000}"#)
        chat.apply(.run(started: true))
        precondition(rows().count == 5 && rows()[4].commentary.isEmpty && rows()[4].isRunning)

        // A file, caption and visual stay outside the fold; an interrupted answer is not a note.
        chat = try state([input, first], running: true)
        try receive(#"{"id":3,"conversationId":4,"role":"assistant","text":"Report","createdAt":2500,"attachments":[{"name":"a.txt","mimeType":"text/plain","digest":"a","size":1}]}"#)
        try receive(second)
        try receive(#"{"id":5,"conversationId":4,"role":"assistant","text":"","createdAt":4000,"visualReplies":[{"title":"Chart","height":200,"digest":"a","size":1}]}"#)
        precondition(rows()[1].liveText(expanded: false) == "Two")
        try receive(#"{"id":6,"conversationId":4,"role":"assistant","text":"Part","createdAt":8000,"stopped":true}"#)
        chat.apply(.run(started: false))
        precondition(rows()[1].messages.map(\.id) == [3, 5, 6] && rows()[1].messages.last?.isStopped == true)

        // The library can split a tool round across pages. Thinking on its own isn't a call.
        func item(_ n: Int, _ key: String, _ content: ItemContent) -> SessionItem {
            SessionItem(id: "channel:studio:4:\(key)", sessionID: "channel:studio:4", sequence: n,
                        createdAt: Date(timeIntervalSince1970: TimeInterval(n)), content: content)
        }
        var boundary: String?
        let newer = ChannelDisplayEntry.saved([
            item(3, "2.1", .toolCall(ToolCall(name: "read", input: "hidden"))),
            item(4, "4", .assistantMessage(text: "Two")),
            item(5, "4.1", .toolCall(ToolCall(name: "bash", input: "hidden"))),
            item(7, "6", .toolCall(ToolCall(name: "thinking", input: "", kind: .thinking))),
            item(8, "6.1", .assistantMessage(text: "Done")),
        ], conversationID: 4, continuing: &boundary)
        let older = ChannelDisplayEntry.saved([
            item(1, "1", .userMessage(text: "Check")), item(2, "2", .assistantMessage(text: "One")),
        ], conversationID: 4, continuing: &boundary)
        chat.entries = older + newer
        checkAnswer()
        print("Channel turn checks passed")
    }
}
