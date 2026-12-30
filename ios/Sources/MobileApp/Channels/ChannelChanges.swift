import Foundation
import WovenProtocol

extension ApplicationModel: ChannelConditions {
    func machine(_ id: String?) -> Machine? { channels.machine(id) }
    func machineID(of channelID: String) -> String? { channels.machineID(of: channelID) }
    func isReady(_ machineID: String) -> Bool { channels.state(of: machineID) == .ready }

    func machinesMoving(_ channelID: String) -> Set<String> {
        var machines = Set(channels.statuses.filter { $0.value.moving?.channelID == channelID }.map(\.key))
        if let listed = listed(channelID), listed.moving { machines.insert(listed.machineID) }
        return machines
    }

    func isGone(_ target: ChannelTarget) -> Bool { channels.isDeleted(target) || listed(target.channelID) == nil }

    func isWorking(_ target: ChannelTarget) -> Bool {
        channels.isRunning(target) || (target.conversationID == nil && channels.isAnyThreadRunning(channelID: target.channelID))
    }

    /// Each server says its library's shape as it connects. `Machine.syncs` is what the device's own link
    /// last saw, which can come later than this connection, and is true before it has seen any.
    func syncs(_ machineID: String) -> Bool? {
        guard let connections = machineConnections, connections.local.isConnected, let own = connections.local.remote?.libraryShape,
              let connection = connections.connection(for: machineID), connection.isConnected, let remote = connection.remote
        else { return nil }
        return remote.libraryShape == own
    }

    private func listed(_ channelID: String) -> ChannelSummary? { channels.channels.first { $0.id == channelID } }
}

/// A change to a channel or thread that was not made, or whose answer was lost.
struct ChannelFailure {
    let refusal: ChannelRefusal?
    /// It names what failed, and in which channel or thread: the person may be on another page by then.
    let text: String
}

extension ChannelsCall {
    /// A runtime's request about one channel, or one of its threads.
    init(_ type: String, _ target: ChannelTarget, _ fields: [String: JSONValue] = [:]) {
        var request = fields
        request["type"] = .string(type)
        request["channelId"] = .string(target.channelID)
        if let thread = target.conversationID { request["conversationId"] = .integer(Int64(thread)) }
        self.init(request: .object(request))
    }
}

/// `ListSavedChannels`, without the chats: a machine of another release can send theirs in another shape.
private struct ListSavedHosts: Request {
    static let method = ListSavedChannels.method
    struct Reply: Codable, Sendable { var channels: [SavedChannel] }
}

extension ApplicationModel {
    /// How long a machine has to answer before a change is refused.
    private static let answerTime = Duration.seconds(5)

    /// Whether neither a machine's list nor the library has the channel. Between two machines' lists, as one
    /// arrives, only the library has it.
    func isGone(channelID: String) async -> Bool {
        guard let local = machineConnections?.local, let saved = await savedChannels(on: local) else { return false }
        return !saved.contains { $0.id == channelID && !$0.trashed } && listed(channelID) == nil
    }

    /// Asks the channel's machine whether the change can be made now, and sends it straight after on the
    /// same connection. `done` is the change in the past tense, as in “renamed”.
    func change<R: Request>(_ change: ChannelChange, to target: ChannelTarget, named name: String, done: String,
                            _ request: R) async -> ChannelFailure? {
        var answers = ChannelAnswers()
        answers.isGone = channels.isDeleted(target)
        answers.machineID = machineID(of: target.channelID)
        let connection = answers.machineID.flatMap { machineConnections?.remotes[$0] }
        if let connection, connection.isConnected {
            answers.wasConnected = true
            let generation = connection.generation
            // At once, so within one limit.
            async let channels = ask(connection, "channels.list", as: ChannelsWire.ChannelsList.self)
            async let runs = change == .delete ? ask(connection, "runs.list", as: ChannelsWire.RunsList.self) : nil
            async let saved = savedChannels(on: connection)
            answers.channels = await channels?.channels
            answers.saved = await saved
            answers.runs = await runs?.runs
            answers.isSameConnection = connection.isConnected && connection.generation == generation
        }
        let refusal = refusal(of: change, for: target, by: answers)
        guard let connection, refusal == nil else {
            let refusal = refusal ?? .away
            return ChannelFailure(refusal: refusal, text: "“\(name)” wasn’t \(done). \(refusal.text)")
        }
        var failure: ChannelFailure?
        do {
            _ = try await connection.call(request)
        } catch let error as ProtocolError {
            failure = ChannelFailure(refusal: nil, text: "“\(name)” wasn’t \(done). \(Self.sentence(error.message))")
        } catch {
            // No answer came: its machine may have made the change, and a move goes on without this device.
            failure = ChannelFailure(refusal: nil, text: "“\(name)” may not have been \(done). The connection to its machine was lost.")
        }
        // The lists hear of a channel's change by themselves; a thread's can be of a channel not followed.
        if target.conversationID != nil { await channels.loadThreads(channelID: target.channelID) }
        if case .move = change { await channels.loadSavedChats() }
        return failure
    }

    private func savedChannels(on connection: ServerConnection) async -> [SavedChannel]? {
        try? await connection.call(ListSavedHosts(), timeout: Self.answerTime).channels
    }

    private func ask<T: Decodable & Sendable>(_ connection: ServerConnection, _ type: String, as: T.Type) async -> T? {
        try? await connection.call(ChannelsCall(request: .object(["type": .string(type)])), timeout: Self.answerTime).decode(T.self)
    }

    /// A runtime's refusal is a phrase: “this channel is moving to another machine”.
    private static func sentence(_ message: String) -> String {
        guard let first = message.first, let last = message.last else { return message }
        return first.uppercased() + message.dropFirst() + (".!?".contains(last) ? "" : ".")
    }
}
