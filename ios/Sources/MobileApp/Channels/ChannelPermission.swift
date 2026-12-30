import WovenProtocol

/// What the person changes about a channel or one of its threads.
enum ChannelChange: Equatable {
    /// Its name or its pin.
    case edit
    /// Deleting it stops the turns it has running.
    case delete
    case move(to: String)
}

/// Why a channel or thread cannot be changed now.
enum ChannelRefusal: Equatable {
    case deleted, away, moving, working
    case destinationAway, cannotSync, alreadyThere

    var text: String {
        switch self {
        case .deleted: "It was deleted."
        case .away: "Its machine is not connected."
        case .moving: "It is moving to another machine. Try again once it is there."
        case .working: "It is working. Try again once it has finished."
        case .destinationAway: "That machine is not connected."
        case .cannotSync: "One of your devices runs another release and can’t sync. Update the one that’s behind, then try again."
        case .alreadyThere: "It is already there."
        }
    }
}

/// How the channels are now. `target` without a thread is the whole channel.
@MainActor
protocol ChannelConditions {
    func machine(_ id: String?) -> Machine?
    func machineID(of channelID: String) -> String?
    func isLive(_ channelID: String) -> Bool
    func isMoving(_ channelID: String) -> Bool
    func isGone(_ target: ChannelTarget) -> Bool
    func isWorking(_ target: ChannelTarget) -> Bool
}

extension ChannelConditions {
    /// Why the change cannot be made now; nil when it can. A menu asks as it shows, and what it opened
    /// asks again before the change is sent: another machine can move, delete or use the channel meanwhile.
    func refusal(of change: ChannelChange, for target: ChannelTarget) -> ChannelRefusal? {
        if isGone(target) { return .deleted }
        guard isLive(target.channelID) else { return .away }
        if isMoving(target.channelID) { return .moving }
        switch change {
        case .edit: return nil
        case .delete: return isWorking(target) ? .working : nil
        case .move(let machineID):
            let owner = self.machineID(of: target.channelID)
            if machineID == owner { return .alreadyThere }
            guard let destination = machine(machineID), destination.isOnline else { return .destinationAway }
            // Each is compared with this device: both match it, or they may not match each other.
            return destination.syncs && machine(owner)?.syncs == true ? nil : .cannotSync
        }
    }
}
