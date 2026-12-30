import WovenProtocol

/// The order the channels' lists were asked for. Answers may arrive in another one, so an answer
/// counts only when it was asked for after the last that counted, and after its list was dropped.
final class ChannelReads {
    enum List: Hashable {
        /// The channels and chats the library holds.
        case saved
        case channels(on: String)
        case runs(on: String)
        case threads(of: String, on: String)

        var machineID: String? {
            switch self {
            case .saved: nil
            case .channels(let machineID), .runs(let machineID), .threads(_, let machineID): machineID
            }
        }
    }

    private var last = 0
    private var counted: [List: Int] = [:]
    private var dropped: [String: Int] = [:]

    /// The place of a question asked now, to give back with its answer.
    func ask() -> Int {
        last += 1
        return last
    }

    /// Whether the answer to what was asked at `asked` still counts.
    func counts(_ asked: Int, for list: List) -> Bool {
        asked > max(counted[list] ?? 0, list.machineID.flatMap { dropped[$0] } ?? 0)
    }

    /// The same, and from now on no older answer counts.
    func take(_ asked: Int, for list: List) -> Bool {
        guard counts(asked, for: list) else { return false }
        counted[list] = asked
        return true
    }

    /// Nothing asked of the list so far counts, or of any list of a machine.
    func drop(_ list: List) { counted[list] = last }
    func drop(machine machineID: String) { dropped[machineID] = last }
}

/// What each machine's channels runtime listed on the connection open now. A list counts only for
/// the machine it was read from, and only until that machine disconnects, restarts or connects
/// again. Until it has answered anew, what the library holds counts.
struct ChannelLists {
    /// A channel's threads on one machine.
    private struct Threads: Hashable {
        let channelID: String
        let machineID: String
    }

    /// The order of every read, the library's too.
    let reads = ChannelReads()
    /// Each machine's channels; none for a machine that has not listed them yet.
    private(set) var channels: [String: [ChannelSummary]] = [:]
    private var threads: [Threads: [ChannelThread]] = [:]
    /// The threads each channel's runtime last listed, on this connection or an earlier one, by which
    /// one deleted meanwhile is told, and when that list was asked for.
    private var lastThreads: [String: (ids: Set<Int>, asked: Int)] = [:]
    /// The threads being read or refused, with the channel as it was listed when they were asked for.
    private var tried: [Threads: ChannelSummary] = [:]

    func hasRead(_ machineID: String) -> Bool { channels[machineID] != nil }

    func listed(_ channelID: String, on machineID: String) -> ChannelSummary? {
        channels[machineID]?.first { $0.id == channelID }
    }

    func threads(of channelID: String, on machineID: String) -> [ChannelThread]? {
        threads[Threads(channelID: channelID, machineID: machineID)]
    }

    /// The threads a channel has as far as is known when they are asked for: those its runtime last
    /// listed, those `saved` and those `open`. One of them that is listed no more was deleted, where one
    /// begun while the list is read is not.
    func known(in channelID: String, saved: [SavedChannelChat], open: [Int]) -> Set<Int> {
        (lastThreads[channelID]?.ids ?? []).union(Self.threads(of: saved)[channelID] ?? []).union(open)
    }

    mutating func set(channels listed: [ChannelSummary], on machineID: String, asked: Int) {
        guard reads.take(asked, for: .channels(on: machineID)) else { return }
        // What was read or asked of a channel that left would be old if it came back.
        for channelID in Set((channels[machineID] ?? []).map(\.id)).subtracting(listed.map(\.id)) {
            let left = Threads(channelID: channelID, machineID: machineID)
            threads[left] = nil
            tried[left] = nil
            reads.drop(.threads(of: channelID, on: machineID))
        }
        channels[machineID] = listed
    }

    /// `known` are the threads there were when these were asked for (`known(in:saved:open:)`).
    mutating func set(threads listed: [ChannelThread], of channelID: String, on machineID: String, asked: Int,
                      known: Set<Int>, deleted: inout DeletedChannelThreads) {
        guard reads.take(asked, for: .threads(of: channelID, on: machineID)) else { return }
        let ids = Set(listed.map(\.conversationId))
        threads[Threads(channelID: channelID, machineID: machineID)] = listed
        lastThreads[channelID] = (ids, asked)
        deleted.listed(ids, known: known, in: channelID, asked: asked, by: .runtime)
    }

    /// The chats the library holds now, each of a channel by the machine it is on; nil when a newer
    /// answer came first. A thread gone since `before` from a channel that is still there was deleted,
    /// here or on another machine.
    func chats(_ saved: SavedChannels, after before: [SavedChannelChat], asked: Int, deleted: inout DeletedChannelThreads) -> [SavedChannelChat]? {
        guard reads.take(asked, for: .saved) else { return nil }
        let hosts = Dictionary(saved.channels.map { ($0.id, $0.hostMachineID) }, uniquingKeysWith: { first, _ in first })
        let chats = saved.chats.filter { hosts[$0.channelID] == $0.session.machineID }
        let now = Self.threads(of: chats), known = Self.threads(of: before.filter { hosts[$0.channelID] == $0.session.machineID })
        for channelID in Set(now.keys).union(known.keys) {
            // Its runtime listed some after the library was asked: those are there.
            let later = lastThreads[channelID].flatMap { $0.asked > asked ? $0.ids : nil } ?? []
            deleted.listed(now[channelID] ?? [], known: (known[channelID] ?? []).subtracting(later), in: channelID, asked: asked, by: .library)
        }
        return chats
    }

    private static func threads(of chats: [SavedChannelChat]) -> [String: Set<Int>] {
        chats.reduce(into: [:]) { if $1.kind == .thread { $0[$1.channelID, default: []].insert($1.conversationID) } }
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
        reads.drop(machine: machineID)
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
