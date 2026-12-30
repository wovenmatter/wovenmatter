import WovenProtocol

/// What each machine's channels runtime listed on the connection open now. A list counts only for
/// the machine it was read from, and only until that machine disconnects, restarts or connects
/// again. Until it has answered anew, what the library holds counts.
struct ChannelLists {
    /// Each machine's channels.
    private(set) var channels: [String: [ChannelSummary]] = [:]
    /// Each machine's threads, by channel.
    private var threads: [String: [String: [ChannelThread]]] = [:]
    /// The machines that have listed their channels, on this connection or an earlier one.
    private var read: Set<String> = []

    func hasRead(_ machineID: String) -> Bool { read.contains(machineID) }

    func threads(of channelID: String, on machineID: String) -> [ChannelThread]? { threads[machineID]?[channelID] }

    mutating func set(channels listed: [ChannelSummary], on machineID: String) {
        channels[machineID] = listed
        // Those of a channel that left would be old if it came back.
        let ids = Set(listed.map(\.id))
        threads[machineID] = threads[machineID]?.filter { ids.contains($0.key) }
        read.insert(machineID)
    }

    mutating func set(threads listed: [ChannelThread], of channelID: String, on machineID: String) {
        threads[machineID, default: [:]][channelID] = listed
    }

    /// The machine disconnected, restarted or connected again.
    mutating func drop(_ machineID: String) {
        channels[machineID] = nil
        threads[machineID] = nil
    }

    /// Every channel on `machines`: as a ready one lists them, else as saved. One that moves can be on two.
    func channels(on machines: [String], ready: (String) -> Bool, saved: [SavedChannel]) -> [ChannelSummary] {
        machines.flatMap { machine in
            if ready(machine), let listed = channels[machine] { return listed }
            return saved.filter { $0.hostMachineID == machine && !$0.trashed }.map(ChannelSummary.init(saved:))
        }
    }
}
