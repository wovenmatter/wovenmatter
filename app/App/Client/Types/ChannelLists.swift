import WovenProtocol

/// What each machine's channels runtime listed on the connection open now. A list counts only for
/// the machine it was read from, and only until that machine disconnects, restarts or connects
/// again. Until it has answered anew, what the library holds counts.
struct ChannelLists {
    /// A channel's threads on one machine.
    struct Threads: Hashable {
        let channelID: String
        let machineID: String
    }

    /// Each machine's channels; none for a machine that has not listed them yet.
    private(set) var channels: [String: [ChannelSummary]] = [:]
    private var threads: [Threads: [ChannelThread]] = [:]
    /// How often each machine's lists were dropped, by which an answer to an earlier question is told.
    private var drops: [String: Int] = [:]

    func hasRead(_ machineID: String) -> Bool { channels[machineID] != nil }

    func lists(_ channelID: String, on machineID: String) -> Bool {
        channels[machineID]?.contains { $0.id == channelID } == true
    }

    func threads(of channelID: String, on machineID: String) -> [ChannelThread]? {
        threads[Threads(channelID: channelID, machineID: machineID)]
    }

    /// What to take along when asking a machine, and to give back with its answer.
    func asking(_ machineID: String) -> Int { drops[machineID, default: 0] }

    /// Whether an answer asked for at `asked` still counts.
    func isCurrent(_ asked: Int, on machineID: String) -> Bool { asked == asking(machineID) }

    mutating func set(channels listed: [ChannelSummary], on machineID: String, asked: Int) {
        guard isCurrent(asked, on: machineID) else { return }
        channels[machineID] = listed
        // Those of a channel that left would be old if it came back.
        let ids = Set(listed.map(\.id))
        threads = threads.filter { $0.key.machineID != machineID || ids.contains($0.key.channelID) }
    }

    mutating func set(threads listed: [ChannelThread], of channelID: String, on machineID: String, asked: Int) {
        guard isCurrent(asked, on: machineID) else { return }
        threads[Threads(channelID: channelID, machineID: machineID)] = listed
    }

    /// The machine disconnected, restarted or connected again.
    mutating func drop(_ machineID: String) {
        channels[machineID] = nil
        threads = threads.filter { $0.key.machineID != machineID }
        drops[machineID, default: 0] += 1
    }

    /// The machine a channel runs on, `saved` being the one the library names. While it moves, both
    /// machines list it until the old one lets it go: the library's counts then.
    func machineID(of channelID: String, saved: String?) -> String? {
        let live = channels.keys.filter { lists(channelID, on: $0) }.sorted()
        if live.count == 1 { return live[0] }
        if let saved, live.isEmpty || live.contains(saved) { return saved }
        return live.first
    }

    /// Of the channels whose threads were asked for, those listed on their machine whose threads
    /// have not been read there: it came back, or the channel moved to it.
    func missingThreads(of asked: Set<String>, machineID: (String) -> String?) -> [Threads] {
        asked.sorted().compactMap { channelID in
            guard let machine = machineID(channelID), lists(channelID, on: machine),
                  threads(of: channelID, on: machine) == nil else { return nil }
            return Threads(channelID: channelID, machineID: machine)
        }
    }

    /// Every channel on `machines`: as a ready one lists them, else as saved. One that moves can be on two.
    func channels(on machines: [String], ready: (String) -> Bool, saved: [SavedChannel]) -> [ChannelSummary] {
        machines.flatMap { machine in
            if ready(machine), let listed = channels[machine] { return listed }
            return saved.filter { $0.hostMachineID == machine && !$0.trashed }.map(ChannelSummary.init(saved:))
        }
    }
}
