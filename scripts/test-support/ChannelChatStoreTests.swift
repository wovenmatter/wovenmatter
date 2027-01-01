import Foundation
import Observation
import WovenProtocol

// The chat store of both apps, run against a stand-in channel: first through every order of what can happen to a
// message, then the cases that are about what it says.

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

/// Something asked of the channel, which waits for the test to bring it there and its answer back.
@MainActor
final class Asked {
    enum Kind { case files, send([String: JSONValue]), stop, open }
    let kind: Kind
    /// What the channel answered, once it got there.
    var answer: JSONValue?
    private var waiting: CheckedContinuation<Bool, Never>?
    private var outcome: Bool?
    init(_ kind: Kind) { self.kind = kind }

    func end(_ arrived: Bool) {
        outcome = arrived
        waiting?.resume(returning: arrived)
        waiting = nil
    }
    /// Its answer, or that it was lost.
    func result() async throws -> JSONValue {
        let arrived = if let outcome { outcome } else { await withCheckedContinuation { waiting = $0 } }
        guard arrived, let answer else { throw ClientError.notConnected }
        return answer
    }
}

/// One press of Send, and how far it got.
@MainActor
final class Press {
    /// Which of the messages the person wrote, and what its note said.
    let message: Int, note: String
    /// The id it went out by, once its files were read.
    var name: String?
    var arrived = false, withdrawn = false
    init(message: Int, note: String) { (self.message, self.note) = (message, note) }
}

/// The conversation as its channel's machine holds it, and the one connection to it. It answers as `channels/src`
/// does: what is queued comes whole, after the entries, with the revision it is of.
@MainActor
final class ServerConnection {
    struct Message { let id: Int, text: String, name: String, digest: String? }
    var live = true
    /// The thread was deleted.
    var isGone = false
    private(set) var entries: [Message] = []
    private(set) var queue: [Message] = []
    var presses: [Press] = []
    private(set) var running = true
    private(set) var revision = 1
    private(set) var contents: [[String: JSONValue]] = []
    private(set) var asked: [Asked] = []
    /// The chat's own subscription, and what was pushed to it and is not there yet.
    private(set) var follower: Asked?
    private(set) var events: [[String]] = []
    private var told = 0
    private var wasQueued: [String] = []
    private var deliver: ((ChannelsEvent) -> Void)?
    /// The subscription is over, and the chat asks for it again on the same connection.
    private var ended: CheckedContinuation<Void, Never>?
    private var next = 1

    // MARK: The app's side

    func ask(_ kind: Asked.Kind) -> Asked {
        if case .send(let fields) = kind, let name = fields["clientId"]?.string { presses.last?.name = name }
        let request = Asked(kind)
        asked.append(request)
        return request
    }

    func follow(_ request: SubscribeChannels, reply: @MainActor (ChannelsOpened) -> Void,
                event: @escaping @MainActor (ChannelsEvent) -> Void, stopOnNotFound: Bool,
                failure: @MainActor (ProtocolError) -> Void) async {
        while !Task.isCancelled {
            let asked = ask(.open)
            follower = asked
            deliver = nil
            events = []
            guard let value = try? await asked.result() else { return }
            if isGone { return failure(ProtocolError(.notFound, "No such thread.")) }
            reply(ChannelsOpened(status: ChannelsStatus(machineID: "m", state: .ready), opened: value))
            if Task.isCancelled { return }
            deliver = event
            await withTaskCancellationHandler {
                await withCheckedContinuation { if Task.isCancelled { $0.resume() } else { ended = $0 } }
            } onCancel: { Task { @MainActor in self.end() } }
        }
    }

    private func end() {
        ended?.resume()
        ended = nil
    }

    func call(_ request: SessionItems) async throws -> [SessionItem] {
        entries.enumerated().map { index, entry in
            SessionItem(id: "channel:m:s:c:1:\(entry.id)", sessionID: "s", sequence: index + 1, createdAt: Date(),
                        content: .userMessage(text: entry.text, attachments: []))
        }
    }

    // MARK: What happens

    /// The first of a kind that is under way: the connection keeps the order of its requests.
    func first(_ check: (Asked) -> Bool) -> Asked? { asked.first(where: check) }

    func arrive(_ request: Asked) {
        switch request.kind {
        case .files: request.answer = .object([:])
        case .send(let fields): request.answer = send(fields)
        case .stop:
            stop()
            request.answer = .object([:])
        case .open:
            request.answer = decode(snapshot())
            if request === follower {
                events = []
                (told, wasQueued) = (revision, queue.map(\.name))
            }
        }
    }

    func answer(_ request: Asked, lost: Bool = false) {
        asked.removeAll { $0 === request }
        request.end(!lost)
    }

    func deliverNext() {
        for event in events.removeFirst() {
            deliver?(.message(decode(#"{"type":"event","channelId":"c","conversationId":1,"event":\#(event)}"#)))
        }
    }
    var canDeliver: Bool { deliver != nil && !events.isEmpty }
    var canEnd: Bool { ended != nil }
    /// The chat has asked for its subscription, or has it.
    var isSettled: Bool { !live || isGone || ended != nil || asked.contains { $0 === follower } }
    /// The chat is about to open again.
    func leave() {
        follower = nil
        end()
    }
    /// The server ends the subscription on a live connection.
    func endFollowing() {
        deliver = nil
        events = []
        leave()
    }

    func disconnect() {
        live = false
        deliver = nil
        events = []
        for request in asked { answer(request, lost: true) }
    }

    private func send(_ fields: [String: JSONValue]) -> JSONValue {
        let name = fields["clientId"]?.string ?? ""
        revision += 1
        presses.last?.arrived = true
        let entry = entries.first { $0.name == name }
        if entry != nil || queue.contains(where: { $0.name == name }) {
            var answer: [String: JSONValue] = ["duplicate": .bool(true), "revision": .integer(Int64(revision))]
            if let entry { answer["entry"] = .integer(Int64(entry.id)) } else { answer["waiting"] = .bool(true) }
            return .object(answer)
        }
        contents.append(fields)
        queue.append(Message(id: 0, text: fields["text"]?.string ?? "", name: name, digest: Self.digest(fields)))
        if running { commit() } else { running = true; receive() }
        return .object(["revision": .integer(Int64(revision))])
    }
    static func digest(_ fields: [String: JSONValue]) -> String? {
        try? fields["attachments"]?.decode([Attachment].self).first?.digest
    }

    /// The running turn takes what waits.
    func receive() {
        for message in queue { add(message.text, message.name, message.digest) }
        queue = []
        commit()
    }

    /// Stop, on any device.
    func stop() {
        for press in presses where press.arrived && queue.contains(where: { $0.name == press.name }) { press.withdrawn = true }
        queue = []
        running = false
        commit(#"{"kind":"run","state":"end"}"#)
    }

    /// Messages from elsewhere.
    func say(_ count: Int, _ text: String) {
        for _ in 0..<count { add(text, "other-\(next)", nil) }
    }

    private func add(_ text: String, _ name: String, _ digest: String?) {
        entries.append(Message(id: next, text: text, name: name, digest: digest))
        next += 1
        events.append([#"{"kind":"entry","entry":\#(wire(entries.last!))}"#])
    }

    /// Tells of the queue when it changed or a message was taken since: after the entries, each of which comes alone.
    private func commit(_ event: String? = nil) {
        var news = [event].compactMap(\.self)
        if told != revision || wasQueued != queue.map(\.name) {
            news.append(#"{"kind":"waiting","waiting":\#(waiting),"revision":\#(revision)}"#)
        }
        (told, wasQueued) = (revision, queue.map(\.name))
        if !news.isEmpty { events.append(news) }
    }

    private func wire(_ entry: Message) -> String {
        #"{"id":\#(entry.id),"conversationId":1,"role":"user","text":"\#(entry.text)","createdAt":1000,"clientId":"\#(entry.name)"}"#
    }
    private var waiting: String { "[" + queue.map { "\"\($0.name)\"" }.joined(separator: ",") + "]" }
    private func decode<T: Decodable>(_ json: String) -> T { try! JSONDecoder().decode(T.self, from: Data(json.utf8)) }
    /// With a page of the newest entries.
    private func snapshot() -> String {
        #"{"channelId":"c","conversationId":1,"mainConversationId":1,"entries":[\#(entries.suffix(200).map(wire).joined(separator: ","))],"#
            + #""running":\#(running),"waiting":\#(waiting),"revision":\#(revision)}"#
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
        let digest = note
        _ = try await server.ask(.files).result()
        return drafts.map { _ in Attachment(name: "Note.md", mimeType: "text/markdown", digest: digest, size: 1) }
    }
    func savedChat(channelID: String, conversationID: Int?) -> SavedChannelChat? {
        SavedChannelChat(session: Session(id: "s", machineID: "m", runtime: .channels, title: "Ada", folderID: nil, archived: false,
                                          goal: nil, createdAt: Date()), channelID: channelID,
                         conversationID: 1, kind: .main, parentConversationID: nil)
    }
    func call(_ type: String, _ fields: [String: JSONValue]) async throws -> JSONValue {
        guard server.live else { throw ClientError.notConnected }
        switch type {
        case "message.send": return try await server.ask(.send(fields)).result()
        case "conversation.abort": return try await server.ask(.stop).result()
        default: throw ClientError.notConnected
        }
    }
    func call<T: Decodable>(_ type: String, _ fields: [String: JSONValue], as: T.Type) async throws -> T { try await call(type, fields).decode(T.self) }
}

// MARK: - Every order

/// One thing that happens, to the person, the connection or the channel.
enum Step: String, CaseIterable {
    case send, filesRead, filesFail, sendArrives, sendAnswered, sendLost
    case eventArrives, turnTakesQueue
    case stopHere, stopArrives, stopAnswered, stopElsewhere
    case disconnect, reconnect, subscriptionEnds, openArrives, openAnswered, oldOpenAnswered, leaveAndReturn
    case noteChanges

    /// How much longer it makes an order. What can happen at any time weighs more, so it happens a few times in one.
    var weight: Int {
        switch self {
        case .subscriptionEnds: 5
        case .stopHere, .stopElsewhere, .disconnect, .noteChanges: 3
        case .leaveAndReturn: 2
        default: 1
        }
    }
}

@main
@MainActor
struct ChannelChatStoreTests {
    let channels = ChannelsStore()
    let chat: ChannelChatStore
    let key = ChannelConversationKey(machineID: "m", channelID: "c", conversationID: nil)
    var server: ServerConnection { channels.server }
    var faded: [String] { chat.pending.map(\.text) }
    var shown: [String] { chat.state.entries.map(\.text) }
    var composer: String { channels.drafts[key].text }

    init() { chat = ChannelChatStore(key: key, channels: channels) }

    /// Lets everything that can go on without the channel go on.
    func settle() async {
        for turn in 0..<20_000 {
            // Not `Task.yield`, which goes by way of another thread.
            await withCheckedContinuation { turn in DispatchQueue.main.async { turn.resume() } }
            if turn > 1, server.isSettled, !chat.loading || server.live, !chat.sending || server.first({ isSend($0) || isFiles($0) }) != nil,
               !chat.stopping || server.first(isStop) != nil { return }
        }
        Self.check(false, "It does not settle: asked \(server.asked.map(\.kind)), sending \(chat.sending), stopping \(chat.stopping), open \(server.isSettled)")
    }

    /// A chat on screen whose channel is in a turn.
    static func opened(saying text: String? = nil) async -> Self {
        let test = Self()
        if let text { test.server.say(1, text) }
        test.chat.attach()
        await test.quiet()
        check(test.chat.isReady)
        return test
    }

    /// Everything under way gets there, and the answers and the news come back.
    func quiet() async {
        for _ in 0..<60 {
            await settle()
            if let request = server.first({ $0.answer == nil }) { server.arrive(request) }
            else if let request = server.first({ _ in true }) { server.answer(request) }
            else if server.canDeliver { server.deliverNext() }
            else if !chat.sending { return }
        }
        Self.check(false, "It never ends: \(server.asked.map(\.kind)), \(server.events), sending \(chat.sending)")
    }

    private func isSend(_ request: Asked) -> Bool { if case .send = request.kind { true } else { false } }
    private func isFiles(_ request: Asked) -> Bool { if case .files = request.kind { true } else { false } }
    private func isStop(_ request: Asked) -> Bool { if case .stop = request.kind { true } else { false } }
    private func isOpen(_ request: Asked) -> Bool { if case .open = request.kind { true } else { false } }

    /// What can happen next, or nil when `step` cannot.
    private func action(_ step: Step) -> (() async -> Void)? {
        func once(_ check: @escaping (Asked) -> Bool, arrived: Bool, _ then: @escaping (Asked) -> Void) -> (() async -> Void)? {
            server.first { check($0) && ($0.answer != nil) == arrived }.map { request in { then(request) } }
        }
        switch step {
        case .send:
            guard chat.isReady, !chat.sending else { return nil }
            let written = (server.presses.last?.message ?? 0) + (composer.isEmpty ? 1 : 0)
            func press() { server.presses.append(Press(message: written, note: channels.note)) }
            if composer.isEmpty {
                guard written < 3 else { return nil }
                return {
                    press()
                    channels.drafts[key].text = Self.words
                    channels.drafts[key].attachments = [.reference(.init(kind: .note, resourceID: "n", titleSnapshot: "Note"))]
                    _ = chat.send(context: nil)
                    // Only the files of one sent again are worth waiting for: until then it may be there.
                    await settle()
                    if let files = server.first(isFiles) { server.arrive(files); server.answer(files) }
                }
            }
            return { press(); _ = chat.send(context: nil) }
        case .filesRead: return once(isFiles, arrived: false) { server.arrive($0); server.answer($0) }
        case .filesFail: return once(isFiles, arrived: false) { server.answer($0, lost: true) }
        case .sendArrives: return once(isSend, arrived: false, server.arrive)
        case .sendAnswered: return once(isSend, arrived: true) { server.answer($0) }
        case .sendLost: return server.first(isSend).map { request in { server.answer(request, lost: true) } }
        case .eventArrives: return server.canDeliver ? { server.deliverNext() } : nil
        case .turnTakesQueue: return server.queue.isEmpty ? nil : { server.receive() }
        case .stopHere: return chat.stopping || !chat.isReady ? nil : { Task { await chat.stop() } }
        case .stopArrives: return once(isStop, arrived: false, server.arrive)
        case .stopAnswered: return once(isStop, arrived: true) { server.answer($0) }
        case .stopElsewhere: return server.queue.isEmpty ? nil : { server.stop() }
        case .disconnect: return !server.live ? nil : { server.disconnect(); chat.reopen() }
        case .reconnect: return server.live ? nil : { server.leave(); server.live = true; chat.reopen() }
        case .subscriptionEnds: return !server.canEnd ? nil : { server.endFollowing() }
        case .openArrives: return once(isOpen, arrived: false, server.arrive)
        case .openAnswered: return once({ $0 === server.follower }, arrived: true) { server.answer($0) }
        // One the chat left for a newer, whenever its answer comes.
        case .oldOpenAnswered: return once({ isOpen($0) && $0 !== server.follower }, arrived: true) { server.answer($0) }
        case .leaveAndReturn:
            return !server.live ? nil : { chat.detach(); server.leave(); chat.attach() }
        case .noteChanges: return channels.note == "second" || server.presses.isEmpty ? nil : { channels.note = "second" }
        }
    }

    /// The same words each time, which someone else said before: only ids tell messages apart.
    private static let words = "Hello"

    /// What is wrong now, if anything. What the last press of Send for each message sent is in the composer, faded, in
    /// the chat or withdrawn by a stop since it arrived, and nowhere twice.
    private func fault(quiet: Bool) -> String? {
        let presses = server.presses, there = server.entries.map(\.name) + server.queue.map(\.name)
        let pressed = there.compactMap { name in presses.first { $0.name == name }.map { "\($0.message) \($0.note)" } }
        if Set(there).count != there.count || Set(pressed).count != pressed.count { return "the channel has a message twice" }
        let faded = chat.pending.map(\.id)
        // What the saved copy has, one that still shows as waiting there can have too.
        guard server.live, !chat.loading else { return Set(faded).count == faded.count ? nil : "a message is faded twice" }
        let inChat = Set(chat.state.entries.map(\.id)), entered = server.entries.filter { inChat.contains($0.id) }.map(\.name)
        let held = composer.isEmpty ? nil : presses.last
        let heldName = presses.last { $0.message == held?.message && $0.name != nil }?.name
        // One whose files were not read was not sent: what came before it proves nothing of it.
        let places = faded + entered + (held?.name.map { [$0] } ?? faded.filter { $0 == heldName })
        if Set(places).count != places.count { return "a message shows twice" }
        for press in Dictionary(grouping: presses, by: \.message).values.compactMap(\.last) where press !== held && !press.withdrawn {
            let isOnItsWay = chat.sending && press === presses.last
            let name = press.name ?? (isOnItsWay ? presses.last { $0.message == press.message && $0.name != nil }?.name : nil)
            guard let name, places.contains(name) else { return "a message is lost" }
        }
        guard quiet else { return nil }
        if Set(faded) != Set(server.queue.map(\.name).filter { $0 != heldName }) { return "faded is not what the channel has queued" }
        if entered.count != server.entries.count { return "an entry does not show" }
        return nil
    }

    /// What tells one state of everything from another.
    private func print() -> [[Substring]] {
        var parts = ["\(chat.pending.map(\.id))", "\(server.entries.map(\.name))", "\(server.queue.map(\.name))",
                     "\(server.running) \(server.live) \(server.events)", "\(composer) \(channels.note) \(shown.count)",
                     "\(chat.loading) \(chat.isReady)"]
        // Everything the store itself remembers, whatever it is called, but not when.
        for child in [Mirror(reflecting: chat), Mirror(reflecting: chat.state), Mirror(reflecting: channels.drafts)].flatMap(\.children) {
            guard let label = child.label, !["key", "channels", "_channels", "following", "paging", "_state", "startedAt", "entries", "_drafts",
                                             "_$observationRegistrar"].contains(label) else { continue }
            parts.append("\(label) \(child.value)")
        }
        for press in server.presses { parts.append("\(press.message) \(press.note) \(press.name ?? "-") \(press.arrived) \(press.withdrawn)") }
        for request in server.asked {
            parts.append("\(request.kind) \(request.answer.map { "\($0)" } ?? "-") \(request === server.follower)")
        }
        // Ids are numbered as they come, and sets and dictionaries print in any order.
        let separators = Array(" ,:()[]{}\"\\".utf8)
        var numbers: [Substring: Substring] = [:]
        return parts.map { part in
            part.utf8.split(whereSeparator: separators.contains).map { word in
                let word = Substring(word)
                guard word.utf8.count == 36 else { return word }
                if numbers[word] == nil { numbers[word] = "#\(numbers.count)" }
                return numbers[word]!
            }.sorted()
        }
    }

    /// The steps of one order, and what came of it.
    private struct Order {
        var steps: [Step] = [], isNew = true, fault: String?
        var description: String { "\(fault ?? ""): \(steps.map(\.rawValue).joined(separator: " "))" }
        var length: Int { steps.reduce(0) { $0 + $1.weight } }
    }

    /// The states the orders reached.
    private static var seen: Set<[[Substring]]> = []

    /// Plays `steps`, or nil when the last cannot follow on the others, and lets everything under way end from a new state.
    private static func play(_ steps: [Step]) async -> Order? {
        let test = await opened(saying: words)
        var order = Order()
        for step in steps {
            guard let action = test.action(step) else { return nil }
            await action()
            await test.settle()
            order.steps.append(step)
        }
        order.fault = test.fault(quiet: false)
        order.isNew = seen.insert(test.print()).inserted
        guard order.fault == nil, order.isNew else { return order }
        if let reconnect = test.action(.reconnect) { await reconnect() }
        await test.quiet()
        order.fault = test.fault(quiet: true).map { "in the end, " + $0 }
        return order
    }

    /// Every order up to `length`, going on once from each state they reach. After each step, and once everything
    /// under way has ended from there, no message may be lost or doubled.
    static func everyOrder(upTo length: Int) async {
        var tried = 0, faults: [String: Order] = [:]
        // By length, so a state is gone on from where most can still follow.
        var waiting = [[Order()]] + Array(repeating: [Order](), count: length)
        for at in 0..<length {
            let next = waiting[at].flatMap { order in Step.allCases.map { order.steps + [$0] } }
            // Many at once wake this thread less often.
            for batch in stride(from: 0, to: next.count, by: 64).map({ next[$0..<min($0 + 64, next.count)] }) {
                let plays = batch.map { steps in Task { await play(steps) } }
                for play in plays {
                    guard let order = await play.value else { continue }
                    tried += 1
                    if let fault = order.fault {
                        if faults[fault] == nil { faults[fault] = order }
                    } else if order.isNew, order.length < length {
                        waiting[order.length].append(order)
                    }
                }
            }
        }
        Swift.print("\(tried) orders into \(seen.count) states")
        check(faults.isEmpty, faults.values.map(\.description).sorted().joined(separator: "\n"))
    }

    /// Says what is wrong, which an optimized `precondition` does not.
    static func check(_ holds: Bool, _ fault: String = "", line: Int = #line) {
        if holds { return }
        Swift.print("line \(line): \(fault)")
        exit(1)
    }

    static func main() async {
        // With steps to play, only those, as a fault names them.
        let steps = CommandLine.arguments.dropFirst().map { Step(rawValue: $0)! }
        if !steps.isEmpty {
            guard let order = await play(steps) else { return check(false, "These steps do not follow on each other.") }
            return check(order.fault == nil, order.description)
        }
        await everyOrder(upTo: 11)
        await editedBeforeSentAgain()
        await sentAgainAsItWas()
        await longAgo()
        await whileAway()
        await inADeletedThread()
    }

    // MARK: - What it says

    /// As each app's Send button does, up to where the answer is lost if it is to be.
    private func send(_ text: String? = nil, context: String? = nil, lost: Bool = false) async {
        if let text { channels.drafts[key].text = text }
        _ = chat.send(context: context)
        await settle()
        if let files = server.first(isFiles) { server.arrive(files); server.answer(files); await settle() }
        guard let request = server.first(isSend) else { return }
        server.arrive(request)
        server.answer(request, lost: lost)
        // The news is late, so the draft is back before the app hears that its message is there.
        await settle()
    }

    /// A draft put back is the same message only while nobody touched it, whatever it says.
    private static func editedBeforeSentAgain() async {
        for edited in ["Yes ", " Yes", "Yes", "Yes, please"] {
            let test = await opened()
            await test.send("Yes", lost: true)
            check(test.composer == "Yes" && test.faded.isEmpty && test.chat.error != nil)
            test.channels.drafts[test.key].text = ""
            test.channels.drafts[test.key].text = edited
            // It stays when the first is heard of, and is sent beside it.
            await test.quiet()
            check(test.composer == edited && test.faded == ["Yes"])
            await test.send()
            check(test.server.queue.count == 2, edited)
        }
        // An editor that writes back what it shows touches nothing.
        let test = await opened()
        await test.send("Yes", lost: true)
        test.channels.drafts[test.key].text = "Yes"
        await test.send()
        check(test.server.queue.count == 1 && test.faded == ["Yes"])
        // Nor does anything keep the same words from being sent twice on purpose.
        await test.send("Yes")
        check(test.server.queue.count == 2 && test.faded == ["Yes", "Yes"])
    }

    /// An attached note goes as it is now, in a message of its own once it changed. What the app adds by itself makes no
    /// other message: the first stands as it came.
    private static func sentAgainAsItWas() async {
        for changed in [true, false] {
            let test = await opened()
            test.channels.drafts[test.key].attachments = [.reference(.init(kind: .note, resourceID: "n", titleSnapshot: "Note"))]
            await test.send("Read this", context: "Plan A", lost: true)
            if changed { test.channels.note = "second" }
            test.channels.thisMachineID = "other"
            await test.send(context: "Plan B")
            await test.quiet()
            check(test.server.queue.map(\.digest) == (changed ? ["first", "second"] : ["first"]))
            check(test.server.contents.map { $0["context"]?.string } == (changed ? ["Plan A", "Plan B"] : ["Plan A"]))
            check(test.faded.count == test.server.queue.count && test.composer.isEmpty && test.chat.error == nil)
        }
    }

    /// One received before the page that is loaded neither waits nor is posted again.
    private static func longAgo() async {
        for lost in [true, false] {
            let test = await opened()
            await test.send("Hello", lost: lost)
            test.server.disconnect()
            test.chat.reopen()
            test.server.receive()
            test.server.say(300, "later")
            await test.action(.reconnect)?()
            await test.quiet()
            check(test.faded.isEmpty && test.composer == (lost ? "Hello" : ""))
            if lost { await test.send() }
            await test.quiet()
            check(test.server.contents.count == 1 && test.faded.isEmpty && test.composer.isEmpty)
        }
    }

    /// While its machine is away a message goes on waiting, whatever the saved copy has with the same words.
    private static func whileAway() async {
        let test = await opened(saying: "Hello")
        await test.send("Hello")
        await test.quiet()
        test.server.disconnect()
        test.chat.reopen()
        await test.settle()
        check(!test.chat.isReady && test.faded == ["Hello"] && test.shown == ["Hello"])
    }

    private static func inADeletedThread() async {
        let test = await opened()
        await test.send("Hello")
        await test.quiet()
        test.server.isGone = true
        test.server.endFollowing()
        await test.quiet()
        check(test.faded.isEmpty && test.chat.error == nil)
    }
}
