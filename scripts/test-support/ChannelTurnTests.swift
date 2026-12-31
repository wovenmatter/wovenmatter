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

        // Page into the middle of a turn, then prepend the rest. The
        // reply keeps its identity as the earlier notes rejoin it.
        chat = try state([second, answer], running: false)
        let pin = ChannelTurn.shown(rows(), from: nil, newest: 1).first!.id
        chat = try state([input, first, second, answer], running: false)
        let rejoined = ChannelTurn.shown(rows(), from: pin, newest: 1)
        precondition(rejoined.startIndex == 1 && rejoined.first?.commentary.count == 2)
        try receive(#"{"id":7,"conversationId":4,"role":"user","text":"Next","createdAt":9000}"#)
        let live = ChannelTurn.shown(rows(), from: pin, newest: 1)
        precondition(live.map(\.id) == [.reply(6), .user(7)])
        precondition(ChannelTurn.shown(rows(), from: .reply(99), newest: 1).first?.id == .user(7))

        chat = try state([input, first], running: true)
        try receive(#"{"id":3,"conversationId":4,"role":"user","text":"One more thing","createdAt":2400,"steering":true}"#)
        try receive(second)
        precondition(rows().count == 3 && rows()[2].startedAt == running.startedAt)
        try receive(#"{"id":6,"conversationId":4,"role":"assistant","text":"","createdAt":8000,"error":"Please sign in","issue":"signIn"}"#)
        chat.apply(.run(started: false))
        precondition(rows()[2].messages[0].needsSignIn && rows()[2].commentary.count == 2)
        try receive(#"{"id":7,"conversationId":4,"role":"user","text":"Try again","createdAt":9000}"#)
        chat.apply(.run(started: true))
        precondition(rows().count == 5 && rows()[4].commentary.isEmpty && rows()[4].isRunning)

        // A goal shows until it is met or deleted. Its own turns and lines are not the person's or the
        // channel's words, on the live stream and in the library's copy alike, and a pause is not a stop.
        chat = try state([input, first], running: true)
        chat.apply(.goal("Ship it"))
        chat.apply(.delta(text: "Tw"))
        try receive(#"{"id":4,"conversationId":4,"role":"assistant","text":"Goal met: Ship it","createdAt":3000,"notice":true}"#)
        precondition(chat.goal == "Ship it" && chat.streaming == "Tw")
        precondition(rows().map(\.id) == [.user(1), .user(4), .working(1)] && rows()[2].commentary.map(\.text) == ["One"])
        try receive(answer)
        chat.apply(.run(started: false))
        chat.apply(.goal(nil))
        precondition(chat.goal == nil && rows().last?.startedAt == running.startedAt)
        let goal = ItemAuthor(channelID: nil, name: "Goal", source: .goal)
        var goalItems = [
            SessionItem(id: "channel:studio:4:9", sessionID: "channel:studio:4", sequence: 9, createdAt: Date(timeIntervalSince1970: 9),
                        content: .userMessage(text: "Continue toward the goal."), author: goal),
        ]
        for (n, kind) in [(10, Notice.Kind.interrupted), (11, .goalMet)] {
            goalItems.append(SessionItem(id: "channel:studio:4:\(n)", sessionID: "channel:studio:4", sequence: n,
                                         createdAt: Date(timeIntervalSince1970: TimeInterval(n)),
                                         content: .notice(Notice(kind: kind, text: "About the goal")), author: goal))
        }
        var goalPage: String?
        let goalEntries = ChannelDisplayEntry.saved(goalItems, conversationID: 4, continuing: &goalPage)
        precondition(goalEntries[0].text == "Continuing toward the goal." && goalEntries[0].sender?.source == .goal)
        precondition(goalEntries.dropFirst().allSatisfy { $0.isNotice && !$0.isStopped && $0.error == nil && $0.exported == nil })

        // Stop during a tool: no partial assistant message is saved. A fresh request
        // must not reopen the progress, reuse the old clock or take the old files.
        let fresh = #"{"id":5,"conversationId":4,"role":"user","text":"New task","createdAt":7000}"#
        let file = #"{"id":3,"conversationId":4,"role":"assistant","text":"Report","createdAt":2500,"attachments":[{"name":"a.txt","mimeType":"text/plain","digest":"a","size":1}]}"#
        for previous in [[input], [input, first], [input, first, file]] {
            chat = try state(previous, running: true)
            chat.apply(.run(started: false))
            let stopped = rows()
            try receive(fresh)
            chat.apply(.run(started: true))
            let working = rows().last!
            precondition(working.id == .working(5) && working.liveText(expanded: false) == nil)
            precondition(working.messages.isEmpty && working.commentary.isEmpty)
            precondition(working.startedAt == Date(timeIntervalSince1970: 7))
            try receive(answer)
            chat.apply(.run(started: false))
            func separateTurns() {
                let turns = rows()
                precondition(turns.map(\.id) == stopped.map(\.id) + [.user(5), .reply(6)])
                precondition(turns.last?.messages.map(\.id) == [6] && turns.last?.commentary.isEmpty == true)
                precondition(turns.last?.startedAt == working.startedAt)
                precondition(turns.flatMap(\.commentary) == stopped.flatMap(\.commentary))
                precondition(Array(turns.dropLast(2)).flatMap(\.messages) == stopped.flatMap(\.messages))
            }
            separateTurns()
            chat = try state(previous + [fresh, answer], running: false)
            separateTurns()
        }

        // A file, caption and visual stay outside the fold; an interrupted answer is not a note.
        chat = try state([input, first], running: true)
        try receive(file)
        try receive(second)
        try receive(#"{"id":5,"conversationId":4,"role":"assistant","text":"","createdAt":4000,"visualReplies":[{"title":"Chart","height":200,"digest":"a","size":1}]}"#)
        precondition(rows()[1].liveText(expanded: false) == "Two")
        try receive(#"{"id":6,"conversationId":4,"role":"assistant","text":"Part","createdAt":8000,"stopped":true}"#)
        chat.apply(.run(started: false))
        precondition(rows()[1].messages.map(\.id) == [3, 5, 6] && rows()[1].messages.last?.isStopped == true)

        // A started session's card stays where it was started, outside the fold and without its call, live, reopened
        // and in the library's copy. What its turn came to takes no row beside the card, but starts the turn it
        // wakes; a question keeps its row.
        let started = #"{"id":3,"conversationId":4,"role":"assistant","text":"","createdAt":2500,"sessions":[{"kind":"subagentStarted","text":"Started “Tests”.","subagents":[{"sessionID":"s-1"}]}]}"#
        func report(_ id: Int, _ outcome: String, session: String = "s-1") -> String {
            #"{"id":\#(id),"conversationId":4,"role":"user","text":"Report","createdAt":\#(id)000,"from":{"name":"Tests","sessionId":"\#(session)","source":"subagent","outcome":"\#(outcome)"}}"#
        }
        let woken = #"{"id":21,"conversationId":4,"role":"assistant","text":"It passed","createdAt":21000}"#
        func quiet(threadStarts: Set<Int> = []) -> Set<Int> { ChannelDisplayEntry.quietReports(chat.entries, threadStarts: threadStarts) }
        func ids(_ quiet: Set<Int>) -> [ChannelTurn.ID] {
            ChannelTurn.rows(chat.entries, running: false, streaming: nil, startedAt: nil, quiet: quiet).map(\.id)
        }
        chat = try state([input, first], running: true)
        try receive(started)
        precondition(rows().count == 2 && rows()[1].isRunning && rows()[1].messages.map(\.id) == [3] && rows()[1].messages[0].isSessionsOnly)
        try receive(answer)
        chat.apply(.run(started: false))
        let live2 = rows()
        chat = try state([input, first, started, answer, report(20, "finished"), woken, report(22, "question")], running: false)
        precondition(rows()[1].messages == live2[1].messages && live2[1].messages.map(\.id) == [3, 6])
        precondition(quiet() == [20] && ids(quiet()) == [.user(1), .reply(6), .reply(21), .user(22)])
        let turn = ChannelTurn.rows(chat.entries, running: false, streaming: nil, startedAt: nil, quiet: quiet())[2]
        precondition(turn.startedAt == Date(timeIntervalSince1970: 20))
        precondition(quiet(threadStarts: [20]).isEmpty)
        // Its card has the name and outcome of the report it stands for, for when its session cannot tell.
        let reported = ChannelDisplayEntry.reports(chat.entries)["s-1"]
        precondition(reported?.name == "Tests" && reported?.report == .finished)
        // A report keeps its row until its card is loaded. The row goes then, and the place stays with the next one.
        let page = [report(20, "failed"), woken, report(23, "stopped", session: "s-2"), report(24, "unreachable")]
        chat = try state(page, running: false)
        precondition(quiet().isEmpty)
        let shown = ChannelTurn.shown(rows(), from: nil, newest: 12)
        chat = try state([input, first, started, answer] + page, running: false)
        let paged = ChannelTurn.rows(chat.entries, running: false, streaming: nil, startedAt: nil, quiet: quiet())
        precondition(quiet() == [20] && shown.first?.id == .user(20))
        precondition(paged[ChannelTurn.firstLeft(of: shown, in: paged)!].id == .reply(21))

        // A message steered in after a session started shows after its card. The turn keeps its clock and notes.
        let steer = #"{"id":4,"conversationId":4,"role":"user","text":"And the docs","createdAt":2600,"steering":true}"#
        for running in [true, false] {
            chat = try state([input, first, started, steer] + (running ? [] : [answer]), running: running)
            precondition(rows().map(\.id) == [.user(1), .published(3), .user(4), running ? .working(1) : .reply(6)])
            precondition(rows().flatMap(\.messages).map(\.id) == [1, 3, 4] + (running ? [] : [6]))
            precondition(rows()[3].commentary.map(\.text) == ["One"] && rows()[3].startedAt == Date(timeIntervalSince1970: 1))
        }

        // The checklist follows the running turn, a reopened chat has it at once, and it
        // goes when the turn ends or another begins, whatever is left open.
        let plan = [PlanEntry(text: "Read", status: .completed), PlanEntry(text: "Fix", status: .inProgress)]
        let opened = try JSONDecoder().decode(ChannelsWire.ConversationSnapshot.self, from: Data(#"""
            {"channelId":"a","conversationId":4,"mainConversationId":1,"entries":[],"running":true,
             "plan":[{"text":"Read","status":"completed"},{"text":"Fix","status":"inProgress"}]}
            """#.utf8))
        chat = ChannelConversationState(snapshot: opened, pending: [])
        precondition(chat.plan == plan)
        try receive(first)
        precondition(chat.plan == plan)
        chat.apply(.run(started: false))
        precondition(chat.plan.isEmpty)
        chat.apply(.run(started: true))
        chat.apply(.plan(plan))
        precondition(chat.plan == plan)
        chat.apply(.plan([]))
        precondition(chat.plan.isEmpty)

        // A message waits, with what is attached to it, until its own entry comes: not one with the same words or none.
        func waiting(_ id: String, _ text: String, _ files: [String] = []) -> ChannelConversationState.Pending {
            .init(id: id, text: text, attachments: files.map {
                .file(AgentFileAttachmentDraft(kind: .file, fileName: $0, mimeType: "application/pdf", sizeBytes: 1, contentHash: $0,
                                               localURL: URL(filePath: "/" + $0)))
            })
        }
        let queued = [waiting("a", "", ["a.pdf"]), waiting("b", "", ["b.pdf"]), waiting("c", "Check"), waiting("d", "Check")]
        chat = try state([input], running: true)
        chat.pending = queued
        // Someone else's message, or one sent earlier.
        try receive(#"{"id":2,"conversationId":4,"role":"user","text":"Check","createdAt":2000,"clientId":"other"}"#)
        try receive(#"{"id":3,"conversationId":4,"role":"user","text":"","createdAt":2000}"#)
        precondition(chat.pending == queued)
        try receive(#"{"id":4,"conversationId":4,"role":"user","text":"Check","createdAt":3000,"clientId":"d"}"#)
        try receive(#"{"id":5,"conversationId":4,"role":"user","text":"","createdAt":3000,"clientId":"b"}"#)
        precondition(chat.pending == [queued[0], queued[2]])
        // Opened again, it is the same.
        let again = try JSONDecoder().decode(ChannelsWire.ConversationSnapshot.self, from: Data(#"""
            {"channelId":"a","conversationId":4,"mainConversationId":1,"running":true,"entries":[\#(input),
             {"id":6,"conversationId":4,"role":"user","text":"","createdAt":4000,"clientId":"a"}]}
            """#.utf8))
        precondition(ChannelConversationState(snapshot: again, pending: chat.pending).pending == [queued[2]])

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
        // The library's copy has a started session after its call, whose words are still a note.
        boundary = nil
        let notice = Notice(kind: .subagentStarted, text: "Started “Tests”.", subagents: [SubagentMark(sessionID: "s-1")])
        chat.entries = ChannelDisplayEntry.saved([
            item(1, "1", .userMessage(text: "Check")), item(2, "2", .assistantMessage(text: "One")),
            item(3, "2.1", .toolCall(ToolCall(name: "woven_start_session", input: "hidden"))), item(4, "2.2", .notice(notice)),
            item(5, "4", .assistantMessage(text: "Done")),
        ], conversationID: 4, continuing: &boundary)
        precondition(rows().count == 2 && rows()[1].commentary.map(\.text) == ["One"])
        precondition(rows()[1].messages.map(\.sessions) == [[notice], []] && rows()[1].messages.allSatisfy { $0.error == nil })
        // A clean finish with no text is not a stop. Its clock ends after the last tool.
        chat.entries = older + ChannelDisplayEntry.saved([
            item(8, "6", .notice(Notice(kind: .turnEnded, text: ""))),
        ], conversationID: 4, continuing: &boundary)
        precondition(rows().count == 2 && rows()[1].commentary.map(\.text) == ["One"])
        let end = rows()[1].messages.last!
        precondition(end.error == nil && !end.isStopped && end.createdAt.timeIntervalSince1970 == 8)

        // A chat attached to a message is refused, in the words files have, only when one message cannot carry it.
        let limit = PutContent.maximumSize
        precondition(limit > AgentMessageAttachmentLimits.maximumFileBytes)
        try AgentMessageAttachmentLimits.check("Chat.md", size: limit, maximumBytes: limit)
        do {
            try AgentMessageAttachmentLimits.check("Chat.md", size: limit + 1, maximumBytes: limit)
            preconditionFailure("A chat over the limit was not refused")
        } catch let error as AgentMessageAttachmentError {
            precondition(error == .fileTooLarge(name: "Chat.md", maximumBytes: limit))
        }

        // A user message at the top of a saved page joins older work only if it steered it.
        for steering in [true, false] {
            boundary = nil
            let page = ChannelDisplayEntry.saved([
                item(7, "5", .userMessage(text: "More", steering: steering)),
                item(8, "6", .assistantMessage(text: "Done")),
            ], conversationID: 4, continuing: &boundary)
            chat.entries = older + page
            precondition(rows().count == (steering ? 3 : 4))
            precondition(rows().last?.commentary.map(\.text) == (steering ? ["One"] : []))
            precondition(rows().last?.startedAt == Date(timeIntervalSince1970: steering ? 1 : 7))
        }
        // A message the person did not send says who did, without the words that tell the channel so,
        // on the live stream and in the library's copy.
        func sent(_ text: String, from: ChannelsWire.MessageSender?) throws -> [ChannelDisplayEntry] {
            var wire = try JSONDecoder().decode(ChannelsWire.DisplayEntry.self, from: Data(input.utf8))
            wire.text = text
            wire.from = from
            var saved = item(1, "1", .userMessage(text: text))
            saved.author = from.map { ItemAuthor(channelID: $0.channelId, name: $0.name, sessionID: $0.sessionId,
                                                 source: $0.source.flatMap(ItemSource.init(rawValue:)),
                                                 channelConversation: $0.conversationId.map { ChannelConversation(id: $0) },
                                                 outcome: $0.outcome.flatMap(SubagentMark.Outcome.init(rawValue:))) }
            boundary = nil
            return [ChannelDisplayEntry(wire)] + ChannelDisplayEntry.saved([saved], conversationID: 4, continuing: &boundary)
        }
        func sender(_ json: String) throws -> ChannelsWire.MessageSender {
            try JSONDecoder().decode(ChannelsWire.MessageSender.self, from: Data(json.utf8))
        }
        let report = "This message is from Woven Matter, not the person: the sessions you started report.\n\nSession “Tests” (session s-1, codex) [finished]:\nOK"
        // What a session says stays whole, even the words of a report; so do reports saved before they were marked.
        for text in ["Done?", report] {
            for entry in try sent(text, from: sender(#"{"name":"Tests","sessionId":"s-1"}"#)) {
                precondition(entry.isUser && entry.text == text && entry.sender?.sessionID == "s-1" && entry.sender?.report == nil)
            }
        }
        for outcome in [SubagentMark.Outcome.failed, .question] {
            for entry in try sent(report, from: sender(#"{"name":"Tests","sessionId":"s-1","source":"subagent","outcome":"\#(outcome.rawValue)"}"#)) {
                precondition(entry.text.isEmpty && entry.sender?.report == outcome)
            }
        }
        for source in [ItemSource.timer, .wakeUp] {
            for entry in try sent("Check the build.", from: sender(#"{"name":"Build check","source":"\#(source.rawValue)"}"#)) {
                precondition(entry.text == "Check the build." && entry.sender?.source == source && entry.sender?.report == nil)
            }
        }
        // An agent known by name alone is still not the person.
        for entry in try sent("Hello", from: sender(#"{"name":"an agent outside Woven Matter"}"#)) {
            precondition(entry.text == "Hello" && entry.sender?.name == "an agent outside Woven Matter")
        }
        let other = try sender(#"{"name":"Ada","channelId":"a-1","conversationId":4}"#)
        for entry in try sent("[Message from channel \"Ada\" (id a-1) in its thread “[x] y” (conversation 4)]\nLook [here]\nplease", from: other) {
            precondition(entry.text == "Look [here]\nplease" && entry.sender?.channelID == "a-1" && entry.sender?.conversationID == 4)
        }
        // A name may hold the end of the line.
        for line in ["[Message from channel \"Ops]\nTeam\" (id a-1) in its main chat (conversation 1)]\n",
                     "[Message from channel \"Ada\" (id a-1) in its thread “a]\nb” (conversation 4)]\n"] {
            for entry in try sent(line + "Hello]\nthere", from: other) { precondition(entry.text == "Hello]\nthere") }
        }
        for entry in try sent("[Message from support]\nHello", from: other) { precondition(entry.text == "[Message from support]\nHello") }
        for entry in try sent(report, from: nil) { precondition(entry.sender == nil && entry.text == report) }

        // An export keeps the words and files a chat shows, and nothing written for the model: the same from
        // the live chat and from the library's copy.
        let files = [Attachment(name: "plan.pdf", mimeType: "application/pdf", digest: "hidden", size: 12),
                     Attachment(name: "rows.csv", mimeType: "text/csv", digest: "hidden", size: 7)]
        let own = [
            item(1, "1", .userMessage(text: "Go", attachments: files)),
            item(2, "2", .toolCall(ToolCall(name: "bash", input: "hidden", output: "hidden"))),
            item(3, "2.1", .toolCall(ToolCall(name: "thinking", input: "hidden", output: "hidden", kind: .thinking))),
            item(4, "2.2", .toolCall(ToolCall(name: "todo", input: "hidden", plan: [PlanEntry(text: "hidden", status: .pending)]))),
            // A password card is a tool call: neither it, its answer nor its use is a message.
            item(5, "2.3", .toolCall(ToolCall(name: "woven_request_secret", input: "hidden", output: "made-up-credential"))),
            item(6, "2.4", .toolCall(ToolCall(name: "woven_use_secret", input: "hidden", output: "made-up-credential"))),
            item(7, "3", .assistantMessage(text: "Done")),
            item(8, "4", .notice(Notice(kind: .interrupted, text: "stopped"))),
        ]
        boundary = nil
        let before = ChannelDisplayEntry.saved(own, conversationID: 4, continuing: &boundary)
        func from(_ source: String, _ outcome: String? = nil) throws -> ChannelsWire.MessageSender {
            try sender(#"{"name":"Tests","sessionId":"s-1""# + source + (outcome.map { #","outcome":"\#($0)""# } ?? "") + "}")
        }
        let received = [
            try sent("[Message from channel \"Ada\" (id a-1) in its thread “[x] y” (conversation 4)]\nLook [here]\nplease", from: other),
            // What a session says is its own words, even the words of a report.
            try sent(report, from: from("")),
            try sent(report, from: from(#","source":"subagent""#, "failed")),
            try sent(report, from: from(#","source":"subagent""#, "question")),
            try sent(report, from: from(#","source":"subagent""#)),
            try sent("Check the build.", from: sender(#"{"name":"Build check","source":"timer"}"#)),
            try sent("Go on.", from: sender(#"{"name":"Wake-up","source":"wakeUp"}"#)),
            // The person's words stay whole, whatever they look like.
            try sent("[Message from channel \"Ada\" (id a-1)]\nHi", from: nil),
        ]
        for copy in 0...1 {
            let exported = String(decoding: ExportedMessage.markdown(
                title: "Eli", (before + received.map { $0[copy] }).compactMap(\.exported)), as: UTF8.self)
            // The live message is stamped at one second, as the saved one is.
            let at = "1970-01-01T00:00:01Z"
            precondition(exported == """
                # Eli

                ## User · \(at)

                Go

                Attachment: plan.pdf (application/pdf, 12 bytes)

                Attachment: rows.csv (text/csv, 7 bytes)

                ## Assistant · 1970-01-01T00:00:07Z

                Done

                ## From Ada · \(at)

                Look [here]
                please

                ## From Tests · \(at)

                \(report)

                ## From Tests · \(at)

                Failed

                ## From Tests · \(at)

                Needs input

                ## From Tests · \(at)

                Finished

                ## Timer · \(at)

                Check the build.

                ## Timer · \(at)

                Go on.

                ## User · \(at)

                [Message from channel "Ada" (id a-1)]
                Hi

                """, exported)
        }

        // A reply's paths are clickable only where its files are: when the channel runs on this machine.
        do {
            let entries = try state([input, first, answer], running: false).entries
            precondition(entries.map { $0.namesFiles(of: "mac", on: "mac") } == [false, false, true])
            precondition(!entries.contains { $0.namesFiles(of: "studio", on: "mac") || $0.namesFiles(of: "studio", on: nil) })
        }

        print("Channel turn checks passed")
    }
}
