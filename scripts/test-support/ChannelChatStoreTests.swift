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
    let window = 200
    private(set) var sends = 0
    /// The connection dropped, until the chat is opened on it again.
    private var dropped = false
    private var opens = 0
    var isFollowed: Bool { follower != nil }
    private var next = 1
    private var follower: (opened: (ChannelsOpened) -> Void, event: (ChannelsEvent) -> Void)?

    func follow(_ request: SubscribeChannels, reply: @escaping @MainActor (ChannelsOpened) -> Void, event: @escaping @MainActor (ChannelsEvent) -> Void,
                stopOnNotFound: Bool, failure: @MainActor (ProtocolError) -> Void) async {
        follower = (reply, event)
        opens += 1
        open()
        let mine = opens
        while !Task.isCancelled { try? await Task.sleep(for: .milliseconds(1)) }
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

    /// What a page of the newest entries shows.
    func open() {
        dropped = false
        let page = entries.suffix(window).map(wire).joined(separator: ",")
        follower?.opened(ChannelsOpened(status: ChannelsStatus(machineID: "m", state: .ready), opened: decode("""
            {"channelId":"c","conversationId":1,"mainConversationId":1,"entries":[\(page)],"running":\(running),"waiting":\(waiting)}
            """)))
    }

    func disconnect() { live = false; follower = nil }

    private func push(_ event: String) {
        guard !dropped else { return }
        follower?.event(.message(decode(#"{"type":"event","channelId":"c","conversationId":1,"event":\#(event)}"#)))
    }

    func send(_ text: String, _ name: String) throws -> JSONValue {
        sends += 1
        let again = queue.contains { $0.name == name } || entries.contains { $0.name == name }
        let lost = losesAnswer
        losesAnswer = false
        if lost { dropped = true }
        if !again {
            queue.append((text, name))
            if running { push(#"{"kind":"waiting","waiting":\#(waiting)}"#) } else { receive() }
        }
        if lost { throw ClientError.notConnected }
        return again ? .object(["duplicate": .bool(true)]) : .object([:])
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

    /// Later messages, from elsewhere.
    func say(_ count: Int) {
        for _ in 0..<count { entries.append((next, "later", "other-\(next)")); next += 1 }
    }
}

@MainActor
final class ChannelsStore {
    let server = ServerConnection()
    let drafts = ChannelDraftStore()
    let thisMachineID: String? = nil
    var library: ServerConnection? { server }
    func server(for channelID: String) -> ServerConnection? { server }
    func isLive(_ channelID: String) -> Bool { server.live }
    func isReadingSaved(_ channelID: String) -> Bool { !server.live }
    func apply(_ status: ChannelsStatus) {}
    func threads(for channelID: String) -> [ChannelThread] { [] }
    func loadThreads(channelID: String) async {}
    func attachments(_ drafts: [AgentMessageAttachmentDraft], for channelID: String) async throws -> [Attachment] { [] }
    func savedChat(channelID: String, conversationID: Int?) -> SavedChannelChat? {
        SavedChannelChat(session: Session(id: "s", machineID: "m", runtime: .channels, title: "Ada", folderID: nil, archived: false,
                                          goal: nil, createdAt: Date()), channelID: channelID,
                         conversationID: 1, kind: .main, parentConversationID: nil)
    }
    func call(_ type: String, _ fields: [String: JSONValue]) async throws -> JSONValue {
        guard server.live else { throw ClientError.notConnected }
        switch type {
        case "message.send": return try server.send(fields["text"]?.string ?? "", fields["clientId"]?.string ?? "")
        case "conversation.abort": server.stop(); return .object([:])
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
    func send(_ text: String? = nil) async {
        if let text { channels.drafts[key].text = text }
        let draft = channels.drafts[key]
        channels.drafts[key] = ChannelDraftStore.Draft()
        await chat.send(draft, context: nil)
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
        await keptWhileAway()
        await goneWhenItWillNotCome()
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

    /// A waiting message stays faded while its machine is away, until it is known to have arrived.
    static func keptWhileAway() async {
        var test = await opened()
        await test.send("Hello")
        await test.send("Hello")
        precondition(test.faded == ["Hello", "Hello"])
        await test.disconnect()
        precondition(test.faded == ["Hello", "Hello"])
        await test.reconnect()
        precondition(test.faded == ["Hello", "Hello"])
        test.server.receive()
        precondition(test.faded.isEmpty && test.shown == ["Hello", "Hello"])

        // It arrived as the machine went away: the saved copy has it, beside the same words said before.
        test = await opened()
        await test.send("Hello")
        test.server.receive()
        await test.send("Hello")
        await test.send("Hello")
        test.server.disconnect()
        let last = test.server.queue.removeLast()
        test.server.receive()
        test.server.queue = [last]
        await test.disconnect()
        precondition(test.shown == ["Hello", "Hello"] && test.faded == ["Hello"])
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
}
