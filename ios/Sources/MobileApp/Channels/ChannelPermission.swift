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
    /// The channel's machine was asked just before the change, and said nothing in time or has no such channel.
    case noAnswer, notThere
    case destinationAway, cannotSync, alreadyThere
    /// A machine has just connected and has not said yet whether it syncs.
    case notKnown

    var text: String {
        switch self {
        case .deleted: "It was deleted."
        case .away: "Its machine is not connected."
        case .moving: "It is moving to another machine. Try again once it is there."
        case .working: "It is working. Try again once it has finished."
        case .noAnswer: "Its machine didn’t answer. Try again."
        case .notThere: "Its machine no longer has it. Try again in a moment."
        case .destinationAway: "That machine is not connected."
        case .cannotSync: "One of your devices runs another release and can’t sync. Update the one that’s behind, then try again."
        case .alreadyThere: "It is already there."
        case .notKnown: "A machine has only just connected. Try again in a moment."
        }
    }
}

/// How the channels are as far as this device knows, which can be old. `target` without a thread is the
/// whole channel.
@MainActor
protocol ChannelConditions {
    func machine(_ id: String?) -> Machine?
    func machineID(of channelID: String) -> String?
    /// The machine is connected and runs channels.
    func isReady(_ machineID: String) -> Bool
    /// The machines that last said the channel moves.
    func machinesMoving(_ channelID: String) -> Set<String>
    func isGone(_ target: ChannelTarget) -> Bool
    func isWorking(_ target: ChannelTarget) -> Bool
    /// Whether the machine and this device run releases that sync; nil until it has said so on the
    /// connection open now.
    func syncs(_ machineID: String) -> Bool?
}

/// What was asked as the person confirmed a change, just before it is sent.
struct ChannelAnswers {
    /// Neither a machine's list nor the library has the channel, or its thread was deleted.
    var isGone = false
    /// The channel's machine as the library names it, and the one the change would go to.
    var host: String?
    var machineID: String?
    /// That machine was connected; then whether what it answered came on the connection open now.
    var wasConnected = false
    var isSameConnection = false
    /// What it answered; nil when it did not in time. The runs are asked for only to delete.
    var channels: [ChannelsWire.ChannelSummary]?
    var runs: [ChannelsWire.Run]?
}

extension ChannelConditions {
    /// Why a menu does not offer the change; nil when it does. Only a hint: `answers` decide.
    func refusal(of change: ChannelChange, for target: ChannelTarget) -> ChannelRefusal? {
        if isGone(target) { return .deleted }
        guard let machineID = machineID(of: target.channelID), isReady(machineID) else { return .away }
        // One that went offline during a move says nothing about now.
        if machinesMoving(target.channelID).contains(where: isReady) { return .moving }
        return switch change {
        case .edit: nil
        case .delete: isWorking(target) ? .working : nil
        case .move(let destination): refusal(from: machineID, to: destination)
        }
    }

    /// Why the change is not made, by what was just asked; nil when it is sent.
    func refusal(of change: ChannelChange, for target: ChannelTarget, by answers: ChannelAnswers) -> ChannelRefusal? {
        if answers.isGone { return .deleted }
        // The machine a channel moves to lists it like any other before the move is certain, and only the
        // library says which of the two it is on.
        guard let machineID = answers.machineID, answers.host == machineID else { return .moving }
        guard answers.wasConnected else { return .away }
        guard answers.isSameConnection, let channels = answers.channels else { return .noAnswer }
        guard let channel = channels.first(where: { $0.id == target.channelID }) else { return .notThere }
        if channel.moving == true { return .moving }
        switch change {
        case .edit: return nil
        case .delete:
            guard let runs = answers.runs else { return .noAnswer }
            guard let run = runs.first(where: { $0.channelId == target.channelID }) else { return nil }
            let isWorking = target.conversationID.map(run.threads.contains) ?? (run.main || !run.threads.isEmpty)
            return isWorking ? .working : nil
        case .move(let destination): return refusal(from: machineID, to: destination)
        }
    }

    private func refusal(from machineID: String, to destination: String) -> ChannelRefusal? {
        if destination == machineID { return .alreadyThere }
        guard machine(destination)?.isOnline == true else { return .destinationAway }
        // Each is compared with this device: both match it, or they may not match each other.
        let syncs = [syncs(machineID), syncs(destination)]
        return syncs.contains(false) ? .cannotSync : syncs.contains(nil) ? .notKnown : nil
    }
}
