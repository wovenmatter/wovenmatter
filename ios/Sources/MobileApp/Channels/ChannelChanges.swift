import Foundation
import WovenProtocol

extension ApplicationModel: ChannelConditions {
    func machine(_ id: String?) -> Machine? { channels.machine(id) }
    func machineID(of channelID: String) -> String? { channels.machineID(of: channelID) }
    func isLive(_ channelID: String) -> Bool { channels.isLive(channelID) }

    func isMoving(_ channelID: String) -> Bool {
        channels.moving(channelID) != nil || channels.channels.first { $0.id == channelID }?.moving == true
    }

    func isGone(_ target: ChannelTarget) -> Bool {
        channels.isDeleted(target) || (channels.hasLoadedChannels && !channels.channels.contains { $0.id == target.channelID })
    }

    func isWorking(_ target: ChannelTarget) -> Bool? {
        guard channels.knowsRunning(target.channelID) else { return nil }
        return channels.isRunning(target) || (target.conversationID == nil && channels.isAnyThreadRunning(channelID: target.channelID))
    }

    /// Each server says its library's shape as it connects. `Machine.syncs` is what the device's own link
    /// last saw, which can come later than this connection, and is true before it has seen any.
    func syncs(_ machineID: String) -> Bool? {
        guard let connections = machineConnections, connections.local.isConnected, let own = connections.local.remote?.libraryShape,
              let connection = connections.connection(for: machineID), connection.isConnected, let remote = connection.remote
        else { return nil }
        return remote.libraryShape == own
    }
}

/// A change to a channel or thread that was not made, or whose answer was lost.
struct ChannelFailure {
    let refusal: ChannelRefusal?
    /// It names what failed, and in which channel or thread: the person may be on another page by then.
    let text: String
}

extension ApplicationModel {
    /// Makes a change if it is allowed now. `done` is the change in the past tense, as in “renamed”.
    func change(_ change: ChannelChange, to target: ChannelTarget, named name: String, done: String,
              _ work: (ChannelsStore) async throws -> Void) async -> ChannelFailure? {
        if let refusal = refusal(of: change, for: target) {
            return ChannelFailure(refusal: refusal, text: "“\(name)” wasn’t \(done). \(refusal.text)")
        }
        do {
            try await work(channels)
            return nil
        } catch let error as ChannelsCallError {
            return ChannelFailure(refusal: nil, text: "“\(name)” wasn’t \(done). \(Self.sentence(error.message))")
        } catch {
            // No answer came: its machine may have made the change, and a move goes on without this device.
            return ChannelFailure(refusal: nil, text: "“\(name)” may not have been \(done). The connection to its machine was lost.")
        }
    }

    /// A runtime's refusal is a phrase: “this channel is moving to another machine”.
    private static func sentence(_ message: String) -> String {
        guard let first = message.first, let last = message.last else { return message }
        return first.uppercased() + message.dropFirst() + (".!?".contains(last) ? "" : ".")
    }
}
