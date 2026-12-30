import Foundation
import WovenProtocol

extension ChannelsStore: ChannelConditions {
    func isMoving(_ channelID: String) -> Bool {
        moving(channelID) != nil || channels.first { $0.id == channelID }?.moving == true
    }

    func isGone(_ target: ChannelTarget) -> Bool {
        isDeleted(target) || (hasLoadedChannels && !channels.contains { $0.id == target.channelID })
    }

    func isWorking(_ target: ChannelTarget) -> Bool {
        isRunning(target) || (target.conversationID == nil && isAnyThreadRunning(channelID: target.channelID))
    }
}

/// A change to a channel or thread that was not made, or whose answer was lost.
struct ChannelFailure {
    let refusal: ChannelRefusal?
    /// It names what failed, and in which channel or thread: the person may be on another page by then.
    let text: String
}

extension ChannelsStore {
    /// Makes a change if it is allowed now. `done` is the change in the past tense, as in “renamed”.
    func make(_ change: ChannelChange, to target: ChannelTarget, named name: String, done: String,
              _ work: (ChannelsStore) async throws -> Void) async -> ChannelFailure? {
        if let refusal = refusal(of: change, for: target) {
            return ChannelFailure(refusal: refusal, text: "“\(name)” wasn’t \(done). \(refusal.text)")
        }
        do {
            try await work(self)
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
