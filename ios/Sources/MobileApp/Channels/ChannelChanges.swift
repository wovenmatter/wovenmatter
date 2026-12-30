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

extension ApplicationModel {
    /// How long a machine has to answer before a change is refused.
    private static let answerTime = Duration.seconds(5)

    /// Whether neither a machine's list nor the library has the channel. Between two machines' lists, as one
    /// arrives, only the library has it.
    func isGone(channelID: String) async -> Bool {
        guard let saved = await savedHosts() else { return false }
        return saved[channelID] == nil && listed(channelID) == nil
    }

    /// Each channel's machine as this device's library names it now, without those in the Trash.
    private func savedHosts() async -> [String: String]? {
        guard let saved = try? await machineConnections?.local.call(ListSavedChannels(), timeout: Self.answerTime) else { return nil }
        return Dictionary(saved.channels.filter { !$0.trashed }.map { ($0.id, $0.hostMachineID) }, uniquingKeysWith: { first, _ in first })
    }

    /// Asks the channel's machine whether the change can be made now, and sends it straight after on the
    /// same connection. `done` is the change in the past tense, as in “renamed”.
    func change<R: Request>(_ change: ChannelChange, to target: ChannelTarget, named name: String, done: String,
                            _ request: R) async -> ChannelFailure? {
        let hosts = await savedHosts()
        var answers = ChannelAnswers()
        answers.host = hosts?[target.channelID]
        answers.isGone = channels.isDeleted(target) || (hosts != nil && answers.host == nil && listed(target.channelID) == nil)
        answers.machineID = machineID(of: target.channelID)
        let connection = answers.machineID.flatMap { machineConnections?.remotes[$0] }
        if let connection, connection.isConnected, answers.host == answers.machineID {
            answers.wasConnected = true
            let generation = connection.generation
            async let channels = ask(connection, "channels.list", as: ChannelsWire.ChannelsList.self)
            async let runs = change == .delete ? ask(connection, "runs.list", as: ChannelsWire.RunsList.self) : nil
            answers.channels = await channels?.channels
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

    private func ask<T: Decodable & Sendable>(_ connection: ServerConnection, _ type: String, as: T.Type) async -> T? {
        try? await connection.call(ChannelsCall(request: .object(["type": .string(type)])), timeout: Self.answerTime).decode(T.self)
    }

    /// A runtime's refusal is a phrase: “this channel is moving to another machine”.
    private static func sentence(_ message: String) -> String {
        guard let first = message.first, let last = message.last else { return message }
        return first.uppercased() + message.dropFirst() + (".!?".contains(last) ? "" : ".")
    }
}
