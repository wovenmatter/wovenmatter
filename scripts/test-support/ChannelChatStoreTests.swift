import Foundation
import Observation
import WovenProtocol

// The chat store of both apps, run against a stand-in channel that queues, loses answers and goes away.

struct AgentRunPlanEntry { let content: String, status: String }
struct ConversationTaskProgress {
    init?(runID: String, planID: String, entries: [AgentRunPlanEntry]) { return nil }
}
struct ConversationCitation: Equatable {
    static func message(_ draft: String, citing citations: [ConversationCitation]) -> String { draft }
}
struct ChannelThread {
    let forkedAt: Int?
    init(_ thread: ChannelsWire.ThreadSummary) { forkedAt = thread.forkedAt }
}
struct ChannelMessageTarget { let entry: Int?, sequence: Int }
enum ClientError: Error { case notConnected }

/// The conversation as its channel's machine holds it, and the one connection to it.
@MainActor
final class ServerConnection {
    var live = true
    var entries: [(id: Int, text: String, name: String)] = []
    var queue: [(text: String, name: String)] = []
    var running = true
    /// The next answer is lost with its connection.
    var losesAnswer = false
    /// The next message does not get there.
    var losesMessage = false
    /// The next stop's answer, or the next opening's, is on its way until this opens: it says how things were as it was asked.
    var holdsStop = false
    var holdsOpening = false
    private var answers: [() -> Void] = []
    func answer() {
        let held = answers
        answers = []
        for answer in held { answer() }
    }
    /// What it was sent with.
    private(set) var contents: [[String: JSONValue]] = []
    /// Events that are behind the answers.
    private var held: [String]?
    let window = 200
    private(set) var sends = 0
    /// The connection dropped, until the chat is opened on it again.
    private var dropped = false
    private var opens = 0
    private var ended = false
    private(set) var isOpening = false
    func endFollowing() { ended = true }
    var isFollowed: Bool { follower != nil }
    private var next = 1
    private var follower: (opened: (ChannelsOpened) -> Void, event: (ChannelsEvent) -> Void)?

    func follow(_ request: SubscribeChannels, opening: @MainActor () -> Void, reply: @escaping @MainActor (ChannelsOpened) -> Void, event: @escaping @MainActor (ChannelsEvent) -> Void,
                stopOnNotFound: Bool, failure: @MainActor (ProtocolError) -> Void) async {
        opens += 1
        let mine = opens
        follower = (reply, event)
        opening()
        open()
        while !Task.isCancelled {
            try? await Task.sleep(for: .milliseconds(1))
            guard ended, !Task.isCancelled else { continue }
            // As the real one does when the server ends it on a live connection.
            ended = false
            opening()
            let snapshot = snapshot()
            isOpening = true
            holdsOpening = false
            await withCheckedContinuation { answered in answers.append { answered.resume() } }
            isOpening = false
            reply(snapshot)
        }
        if opens == mine { follower = nil }
    }

    func call(_ request: SessionItems) async throws -> [SessionItem] {
        entries.enumerated().map { index, entry in
            SessionItem(id: "channel:m:s:c:1:\(entry.id)", sessionID: "s", sequence: index + 1, createdAt: Date(),
                        content: .userMessage(text: entry.text, attachments: []))
        }
    }

    private func wire(_ entry: (id: Int, text: String, name: String)) -> String {
        #"{"id":\#(entry.id),"conversationId":1,"role":"user","text":"\#(entry.text)","createdAt":1000,"clientId":"\#(entry.name)"}"#
    }
    private var waiting: String { "[" + queue.map { "\"\($0.name)\"" }.joined(separator: ",") + "]" }
    private func decode<T: Decodable>(_ json: String) -> T { try! JSONDecoder().decode(T.self, from: Data(json.utf8)) }

    /// What a page of the newest entries shows. `saying`: the queue as it was a moment ago.
    func open(saying queued: [String]? = nil) {
        dropped = false
        follower?.opened(snapshot(saying: queued))
    }

    private func snapshot(saying queued: [String]? = nil) -> ChannelsOpened {
        let page = entries.suffix(window).map(wire).joined(separator: ",")
        return ChannelsOpened(status: ChannelsStatus(machineID: "m", state: .ready), opened: decode("""
            {"channelId":"c","conversationId":1,"mainConversationId":1,"entries":[\(page)],"running":\(running),"waiting":\(queued == nil ? waiting : "[]")}
            """))
    }

    func disconnect() { live = false; follower = nil }

    private func push(_ event: String) {
        guard !dropped else { return }
        if held != nil { held?.append(event); return }
        follower?.event(.message(decode(#"{"type":"event","channelId":"c","conversationId":1,"event":\#(event)}"#)))
    }

    func holdEvents() { held = [] }
    func releaseEvents() {
        let events = held ?? []
        held = nil
        for event in events { push(event) }
    }

    func send(_ fields: [String: JSONValue]) throws -> JSONValue {
        let text = fields["text"]?.string ?? "", name = fields["clientId"]?.string ?? ""
        sends += 1
        if losesMessage {
            losesMessage = false
            throw ClientError.notConnected
        }
        let again = queue.contains { $0.name == name } || entries.contains { $0.name == name }
        let lost = losesAnswer
        losesAnswer = false
        if lost { dropped = true }
        if !again {
            contents.append(fields)
            queue.append((text, name))
            if running { push(#"{"kind":"waiting","waiting":\#(waiting)}"#) } else { receive() }
        }
        if lost { throw ClientError.notConnected }
        guard again else { return .object([:]) }
        return .object(["duplicate": .bool(true)].merging(queue.contains { $0.name == name } ? ["waiting": .bool(true)] : [:]) { $1 })
    }

    /// The running turn takes what waits.
    func receive() {
        for message in queue {
            entries.append((next, message.text, message.name))
            next += 1
            push(#"{"kind":"entry","entry":\#(wire(entries.last!))}"#)
        }
        queue = []
        push(#"{"kind":"waiting","waiting":[]}"#)
    }

    /// Stop, on any device.
    func stop() {
        queue = []
        running = false
        push(#"{"kind":"waiting","waiting":[]}"#)
        push(#"{"kind":"run","state":"end"}"#)
    }

    /// The same, asked by this app.
    func stopAsked() async {
        stop()
        guard holdsStop else { return }
        holdsStop = false
        await withCheckedContinuation { answered in answers.append { answered.resume() } }
    }

    /// Later messages, from elsewhere.
    func say(_ count: Int, _ text: String = "later") {
        for _ in 0..<count { entries.append((next, text, "other-\(next)")); next += 1 }
    }
}

@MainActor
final class ChannelsStore {
    let server = ServerConnection()
    let drafts = ChannelDraftStore()
    var thisMachineID: String? = "here"
    var library: ServerConnection? { server }
    func server(for channelID: String) -> ServerConnection? { server }
    func isLive(_ channelID: String) -> Bool { server.live }
    func isReadingSaved(_ channelID: String) -> Bool { !server.live }
    func apply(_ status: ChannelsStatus) {}
    func threads(for channelID: String) -> [ChannelThread] { [] }
    func loadThreads(channelID: String) async {}
    /// What the attached note says now.
    var note = "first"
    func attachments(_ drafts: [AgentMessageAttachmentDraft], for channelID: String) async throws -> [Attachment] {
        drafts.map { _ in Attachment(name: "Note.md", mimeType: "text/markdown", digest: note, size: 1) }
    }
    func savedChat(channelID: String, conversationID: Int?) -> SavedChannelChat? {
        SavedChannelChat(session: Session(id: "s", machineID: "m", runtime: .channels, title: "Ada", folderID: nil, archived: false,
                                          goal: nil, createdAt: Date()), channelID: channelID,
                         conversationID: 1, kind: .main, parentConversationID: nil)
    }
    /// Runs once, as the next message goes out.
    var beforeSending: (() async -> Void)?
    func call(_ type: String, _ fields: [String: JSONValue]) async throws -> JSONValue {
        if type == "message.send", let before = beforeSending { beforeSending = nil; await before() }
        guard server.live else { throw ClientError.notConnected }
        switch type {
        case "message.send": return try server.send(fields)
        case "conversation.abort": await server.stopAsked(); return .object([:])
        default: throw ClientError.notConnected
        }
    }
    func call<T: Decodable>(_ type: String, _ fields: [String: JSONValue], as: T.Type) async throws -> T { try await call(type, fields).decode(T.self) }
}

@main
@MainActor
struct ChannelChatStoreTests {
    let channels = ChannelsStore()
    let chat: ChannelChatStore
    let key = ChannelConversationKey(machineID: "m", channelID: "c", conversationID: nil)
    var server: ServerConnection { channels.server }
    var faded: [String] { chat.state.pending.map(\.text) }
    var shown: [String] { chat.state.entries.map(\.text) }
    var composer: String { channels.drafts[key].text }

    init() { chat = ChannelChatStore(key: key, channels: channels) }

    /// A chat on screen whose channel is in a turn (`running`).
    static func opened(running: Bool = true) async -> Self {
        let test = Self()
        test.server.running = running
        test.chat.attach()
        await test.until { test.chat.isReady }
        return test
    }

    func until(_ line: Int = #line, _ check: () -> Bool) async {
        for _ in 0..<2000 where !check() { try? await Task.sleep(for: .milliseconds(1)) }
        precondition(check(), "line \(line): faded \(faded), shown \(shown.suffix(5)), composer \(composer)")
    }

    /// As each app's Send button does.
    func send(_ text: String? = nil, context: String? = nil) async {
        if let text { channels.drafts[key].text = text }
        await chat.send(context: context)?.value
    }

    func disconnect() async {
        server.disconnect()
        chat.reopen()
        await until { !chat.loading }
    }

    func reconnect() async {
        server.live = true
        chat.reopen()
        await until { chat.isReady }
    }

    static func main() async {
        await sentAgain()
        await onlyWhatWasSent()
        await onlyUntouched()
        await keptWhileAway()
        await neverByItsWords()
        await lostWithTheSameWordsThere()
        await repeatedWhileQueued()
        await goneWhenItWillNotCome()
        await stopAnsweredLate()
        await openedFromBefore()
    }

    /// The same draft sent again after its answer was lost is there once; a changed one is another message, and so are the same words on purpose.
    static func sentAgain() async {
        for running in [true, false] {
            // Sent again before the app hears that it arrived.
            var test = await opened(running: running)
            test.server.losesAnswer = true
            await test.send("Hello")
            precondition(test.composer == "Hello" && test.faded.isEmpty && test.chat.error != nil)
            await test.send()
            test.server.receive()
            test.server.open()
            precondition(test.server.sends == 2 && test.server.entries.map(\.text) == ["Hello"] && test.composer.isEmpty)
            precondition(test.faded.isEmpty && test.shown == ["Hello"])
            await test.send("Hello")
            test.server.receive()
            precondition(test.shown == ["Hello", "Hello"] && test.faded.isEmpty)

            // Changed first.
            test = await opened(running: running)
            test.server.losesAnswer = true
            await test.send("Hello")
            await test.send("Hello again")
            test.server.receive()
            precondition(test.server.entries.map(\.text) == ["Hello", "Hello again"])

            // Heard of once connected again: it leaves the composer, and waits in the chat or is there.
            test = await opened(running: running)
            test.server.losesAnswer = true
            await test.send("Hello")
            await test.disconnect()
            await test.reconnect()
            precondition(test.composer.isEmpty && test.chat.error == nil)
            precondition(test.faded == (running ? ["Hello"] : []) && test.shown == (running ? [] : ["Hello"]))

            // What the person wrote since stays.
            test = await opened(running: running)
            test.server.losesAnswer = true
            await test.send("Hello")
            test.channels.drafts[test.key].text = "Hello there"
            await test.disconnect()
            await test.reconnect()
            precondition(test.composer == "Hello there")
        }
        // Received long ago, out of the page's reach: sent again it neither posts nor waits.
        let test = await opened(running: false)
        test.server.losesAnswer = true
        await test.send("Hello")
        test.server.say(300)
        await test.disconnect()
        await test.reconnect()
        await test.send()
        precondition(test.server.entries.filter { $0.text == "Hello" }.count == 1 && test.faded.isEmpty && test.composer.isEmpty)
    }

    /// Sent again with anything else in it, it is another message, however alike the draft looks.
    static func onlyWhatWasSent() async {
        for edited in [true, false] {
            let test = await opened()
            test.channels.drafts[test.key].attachments = [.reference(.init(kind: .note, resourceID: "n", titleSnapshot: "Note"))]
            test.server.losesAnswer = true
            await test.send("Read this")
            precondition(test.channels.drafts[test.key].attachments.count == 1)
            if edited { test.channels.note = "second" }
            await test.send()
            let digests = test.server.contents.map { try? $0["attachments"]?.decode([Attachment].self).first?.digest }
            precondition(digests == (edited ? ["first", "second"] : ["first"]), "\(digests)")
            precondition(test.faded == ["Read this"])
            test.server.open()
            test.server.receive()
            precondition(test.faded.isEmpty && test.shown.count == (edited ? 2 : 1))
        }
        // What the app adds by itself makes no other message: the first stands as it came, and one that did not come goes as things are now.
        for arrived in [true, false] {
            let test = await opened()
            if arrived { test.server.losesAnswer = true } else { test.server.losesMessage = true }
            await test.send("Sum this up", context: "Plan A")
            test.channels.thisMachineID = "other"
            await test.send(context: "Plan B")
            precondition(test.server.sends == 2 && test.server.contents.map { $0["context"]?.string } == [arrived ? "Plan A" : "Plan B"])
            precondition(test.faded == ["Sum this up"] && test.composer.isEmpty)
        }
    }

    /// The draft put back is the same message only while nobody touched it, whatever it says.
    static func onlyUntouched() async {
        func lost() async -> Self {
            let test = await opened()
            test.server.losesAnswer = true
            await test.send("Yes")
            return test
        }
        // Cleared and written again on purpose: it stays when the first is heard of, and is sent beside it.
        var test = await lost()
        test.channels.drafts[test.key].text = ""
        test.channels.drafts[test.key].text = "Yes"
        await test.disconnect()
        await test.reconnect()
        precondition(test.composer == "Yes" && test.faded == ["Yes"])
        await test.send()
        test.server.receive()
        precondition(test.shown == ["Yes", "Yes"] && test.faded.isEmpty)

        for changed in ["Yes ", " Yes", "Yes"] {
            test = await lost()
            test.channels.drafts[test.key].text = ""
            test.channels.drafts[test.key].text = changed
            await test.send()
            precondition(test.server.queue.count == 2, changed)
        }
        // An editor that writes back what it shows touches nothing.
        test = await lost()
        test.channels.drafts[test.key].text = "Yes"
        await test.send()
        precondition(test.server.queue.count == 1)
    }

    /// A waiting message stays faded while its machine is away, until it is known to have arrived.
    static func keptWhileAway() async {
        let test = await opened()
        await test.send("Hello")
        await test.send("Hello")
        precondition(test.faded == ["Hello", "Hello"])
        await test.disconnect()
        precondition(test.faded == ["Hello", "Hello"])
        await test.reconnect()
        precondition(test.faded == ["Hello", "Hello"])
        test.server.receive()
        precondition(test.faded.isEmpty && test.shown == ["Hello", "Hello"])
    }

    /// Only its own id says that a message arrived, never the same words from another device.
    static func neverByItsWords() async {
        let test = await opened()
        await test.send("Hello")
        test.server.say(1, "Hello")
        await test.disconnect()
        precondition(test.shown == ["Hello"] && test.faded == ["Hello"])
        await test.reconnect()
        precondition(test.faded == ["Hello"])
    }

    /// Nor do they keep a draft that never got there from coming back.
    static func lostWithTheSameWordsThere() async {
        let test = await opened()
        test.server.say(1, "Hello")
        test.channels.beforeSending = { [chat = test.chat, server = test.server] in
            server.disconnect()
            chat.reopen()
            while chat.loading { try? await Task.sleep(for: .milliseconds(1)) }
        }
        await test.send("Hello")
        precondition(test.composer == "Hello" && test.faded.isEmpty)
    }

    /// The answer to a repeat can be ahead of the news that it is queued.
    static func repeatedWhileQueued() async {
        let test = await opened()
        test.server.losesAnswer = true
        await test.send("Hello")
        test.server.open(saying: [])
        test.server.holdEvents()
        await test.send()
        precondition(test.faded == ["Hello"])
        test.server.releaseEvents()
        precondition(test.faded == ["Hello"])
        test.server.receive()
        precondition(test.faded.isEmpty && test.shown == ["Hello"])
    }

    /// It is gone once a stop on any device withdrew it, and when it came long before the chat is opened again.
    static func goneWhenItWillNotCome() async {
        var test = await opened()
        await test.send("Hello")
        test.server.stop()
        precondition(test.faded.isEmpty && test.composer.isEmpty)

        for stopped in [true, false] {
            test = await opened()
            await test.send("Hello")
            test.chat.detach()
            await test.until { !test.server.isFollowed }
            if stopped { test.server.stop() } else { test.server.receive(); test.server.say(300) }
            test.chat.attach()
            await test.until { test.chat.isReady && test.faded.isEmpty }
        }
    }

    /// The answer to a stop settles what waited as it was asked, never a message sent since.
    static func stopAnsweredLate() async {
        for arrives in [true, false] {
            let test = await opened()
            await test.send("Before")
            test.server.holdsStop = true
            let stopping = Task { await test.chat.stop() }
            await test.until { test.chat.stopping && !test.server.running }
            if arrives {
                await test.send("After")
                test.server.answer()
                await stopping.value
                precondition(test.faded == (test.server.queue.isEmpty ? [] : ["After"]) && test.composer.isEmpty)
            } else {
                // The answer comes while the message is on its way, which then fails.
                test.channels.beforeSending = { [server = test.server] in
                    server.answer()
                    await stopping.value
                    server.losesMessage = true
                }
                await test.send("After")
                precondition(test.server.entries.isEmpty && test.faded.isEmpty)
                precondition(test.composer == "After" && test.chat.error != nil)
            }
        }
        // One taken meanwhile, behind another turn, stays until its entry comes.
        let test = await opened()
        test.server.holdsStop = true
        let stopping = Task { await test.chat.stop() }
        await test.until { test.chat.stopping && !test.server.running }
        test.server.running = true
        await test.send("After")
        test.server.answer()
        await stopping.value
        precondition(test.faded == ["After"])
        test.server.receive()
        precondition(test.faded.isEmpty && test.shown == ["After"])
    }

    /// A chat opened again on the same connection, as its server asks, can show it as it was before a message
    /// that was taken meanwhile.
    static func openedFromBefore() async {
        let test = await opened()
        await test.send("Before")
        test.server.holdsOpening = true
        test.server.endFollowing()
        await test.until { !test.server.holdsOpening }
        test.server.receive()
        await test.send("Meanwhile")
        precondition(test.faded.contains("Meanwhile"))
        test.server.answer()
        await test.until { !test.server.isOpening }
        precondition(test.faded.contains("Meanwhile"))
        test.server.receive()
        precondition(!test.faded.contains("Meanwhile") && test.shown.contains("Meanwhile"))
    }
}
