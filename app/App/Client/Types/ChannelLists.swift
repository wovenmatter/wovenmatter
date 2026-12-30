import WovenProtocol

/// What each machine's channels runtime listed on the connection open now. A list counts only for
/// the machine it was read from, and only until that machine disconnects, restarts or connects
/// again. Until it has answered anew, what the library holds counts.
struct ChannelLists {
    /// A channel's threads on one machine.
    private struct Threads: Hashable {
        let channelID: String
        let machineID: String
    }

    /// Each machine's channels; none for a machine that has not listed them yet.
    private(set) var channels: [String: [ChannelSummary]] = [:]
    /// Each list with which reading it came from.
    private var threads: [Threads: (list: [ChannelThread], reading: Int)] = [:]
    /// The threads each channel's runtime last listed, on this connection or an earlier one, by which
    /// one deleted meanwhile is told.
    private var lastThreads: [String: Set<Int>] = [:]
    /// How often each machine's lists were dropped, by which an answer to an earlier question is told.
    private var drops: [String: Int] = [:]
    /// How often each channel left a machine's list, by which an answer from before it did is told.
    private var departures: [Threads: Int] = [:]
    /// The threads being read or refused, with the channel as it was listed when they were asked for.
    private var tried: [Threads: ChannelSummary] = [:]

    func hasRead(_ machineID: String) -> Bool { channels[machineID] != nil }

    func listed(_ channelID: String, on machineID: String) -> ChannelSummary? {
        channels[machineID]?.first { $0.id == channelID }
    }

    func threads(of channelID: String, on machineID: String) -> [ChannelThread]? {
        threads[Threads(channelID: channelID, machineID: machineID)]?.list
    }

    func lastThreads(of channelID: String) -> Set<Int> { lastThreads[channelID] ?? [] }

    /// What to take along when asking a machine, and to give back with its answer.
    func asking(_ machineID: String) -> Int { drops[machineID, default: 0] }

    /// The same, for a channel's threads.
    func asking(threadsOf channelID: String, on machineID: String) -> Int {
        asking(machineID) + departures[Threads(channelID: channelID, machineID: machineID), default: 0]
    }

    /// Whether an answer asked for at `asked` still counts.
    func isCurrent(_ asked: Int, on machineID: String) -> Bool { asked == asking(machineID) }

    mutating func set(channels listed: [ChannelSummary], on machineID: String, asked: Int) {
        guard isCurrent(asked, on: machineID) else { return }
        // What was read or asked of a channel that left would be old if it came back.
        for channelID in Set((channels[machineID] ?? []).map(\.id)).subtracting(listed.map(\.id)) {
            let left = Threads(channelID: channelID, machineID: machineID)
            threads[left] = nil
            tried[left] = nil
            departures[left, default: 0] += 1
        }
        channels[machineID] = listed
    }

    /// `reading` counts up with each question, and `known` are the threads there were when it was asked.
    /// Returns those of them deleted since, which are listed no more.
    mutating func set(threads listed: [ChannelThread], of channelID: String, on machineID: String, asked: Int,
                      reading: Int, known: Set<Int>) -> Set<Int> {
        guard asked == asking(threadsOf: channelID, on: machineID) else { return [] }
        let key = Threads(channelID: channelID, machineID: machineID)
        let ids = Set(listed.map(\.conversationId))
        // A list asked for earlier than the one shown may lack a thread begun since.
        if reading > threads[key]?.reading ?? 0 {
            threads[key] = (listed, reading)
            lastThreads[channelID] = ids
        }
        return known.subtracting(ids)
    }

    /// A channel's threads are being read, or were refused, as `channel` was listed: they are not
    /// missing until that changes.
    mutating func setTried(_ channel: ChannelSummary) {
        guard listed(channel.id, on: channel.machineID) == channel else { return }
        tried[Threads(channelID: channel.id, machineID: channel.machineID)] = channel
    }

    /// The machine disconnected, restarted or connected again.
    mutating func drop(_ machineID: String) {
        channels[machineID] = nil
        threads = threads.filter { $0.key.machineID != machineID }
        tried = tried.filter { $0.key.machineID != machineID }
        drops[machineID, default: 0] += 1
    }

    /// The machine a channel runs on, `saved` being the one the library names. While it moves, both
    /// machines list it until the old one lets it go: the library's counts then.
    func machineID(of channelID: String, saved: String?) -> String? {
        let live = channels.keys.filter { listed(channelID, on: $0) != nil }.sorted()
        if live.count == 1 { return live[0] }
        if let saved, live.isEmpty || live.contains(saved) { return saved }
        return live.first
    }

    /// Of the channels whose threads are wanted, those listed on their machine whose threads have not
    /// been read or tried there: it came back, or the channel moved to it.
    func missingThreads(of wanted: Set<String>, machineID: (String) -> String?) -> [ChannelSummary] {
        wanted.sorted().compactMap { channelID in
            guard let machine = machineID(channelID), let channel = listed(channelID, on: machine),
                  threads(of: channelID, on: machine) == nil,
                  tried[Threads(channelID: channelID, machineID: machine)] != channel else { return nil }
            return channel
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
