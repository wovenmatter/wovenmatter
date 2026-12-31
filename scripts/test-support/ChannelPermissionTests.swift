import Foundation
import WovenProtocol

/// A menu goes by what the device last heard. Whether a change is made goes by what the channel's machine
/// answers as the person confirms it.
@main
@MainActor
struct ChannelPermissionTests {
    /// Channel `c` on `mac`, with thread 7, as the device last heard.
    final class Channels: ChannelConditions {
        var machines = [ChannelPermissionTests.machine("mac"), ChannelPermissionTests.machine("linux")]
        var owner: String? = "mac"
        var ready: Set<String> = ["mac", "linux"], moving: Set<String> = []
        var gone: Set<Int?> = [], working: Set<Int?> = []
        /// What each machine said as it connected; none for one that has not yet.
        var syncs: [String: Bool] = ["mac": true, "linux": true]

        func machine(_ id: String?) -> Machine? { machines.first { $0.id == id } }
        func machineID(of channelID: String) -> String? { owner }
        func isReady(_ machineID: String) -> Bool { ready.contains(machineID) }
        func machinesMoving(_ channelID: String) -> Set<String> { moving }
        func isGone(_ target: ChannelTarget) -> Bool { gone.contains(nil) || gone.contains(target.conversationID) }
        func isWorking(_ target: ChannelTarget) -> Bool {
            target.conversationID == nil ? !working.isEmpty : working.contains(target.conversationID)
        }
        func syncs(_ machineID: String) -> Bool? { syncs[machineID] }
    }

    static func machine(_ id: String, connection: MachineConnectionState = .online) -> Machine {
        Machine(id: id, name: id, ownName: id, platform: .mac, isThisMachine: false, connection: connection, runtimes: [])
    }

    static func listed(_ id: String, moving: Bool? = nil) -> ChannelsWire.ChannelSummary {
        var fields: [String: JSONValue] = ["id": .string(id), "name": .string(id), "createdAt": .string(""), "profileId": .string(""),
                                           "profileName": .string(""), "defaultProfile": .bool(true)]
        if let moving { fields["moving"] = .bool(moving) }
        return try! JSONValue.object(fields).decode(ChannelsWire.ChannelSummary.self)
    }

    static func run(_ id: String, main: Bool, threads: [Int]) -> ChannelsWire.Run {
        try! JSONValue.object(["channelId": .string(id), "main": .bool(main), "threads": .array(threads.map { .integer(Int64($0)) })])
            .decode(ChannelsWire.Run.self)
    }

    /// The channel in a machine's own library, on `host`.
    static func saved(on host: String, trashed: Bool = false) -> [SavedChannel] {
        [SavedChannel(id: "other", hostMachineID: "elsewhere", name: "other", trashed: true, createdAt: .now),
         SavedChannel(id: "c", hostMachineID: host, name: "c", trashed: trashed, createdAt: .now)]
    }

    /// The machine the change goes to lists the channel and names itself as its machine, and nothing runs.
    static func answers(_ change: (inout ChannelAnswers) -> Void = { _ in }) -> ChannelAnswers {
        var answers = ChannelAnswers(machineID: "mac", wasConnected: true, isSameConnection: true,
                                     channels: [listed("other", moving: true), listed("c")], saved: saved(on: "mac"), runs: [])
        change(&answers)
        return answers
    }

    static func check(_ passed: Bool, line: UInt = #line) { precondition(passed, "line \(line)") }

    static func main() {
        let channel = ChannelTarget(machineID: "mac", channelID: "c")
        let thread = ChannelTarget(machineID: "mac", channelID: "c", conversationID: 7)
        let move = ChannelChange.move(to: "linux")
        let changes = [ChannelChange.edit, .delete, move]

        for target in [channel, thread] {
            for change in changes {
                func refusal(_ happens: (inout ChannelAnswers) -> Void) -> ChannelRefusal? {
                    Channels().refusal(of: change, for: target, by: answers(happens))
                }
                check(refusal { _ in } == nil)
                // A move under way: the machine it leaves says so.
                check(refusal { $0.channels = [listed("c", moving: true)] } == .moving)
                // The machine it goes to lists it like any other. It names the one it leaves until the move is
                // certain, or none before that one's row has come.
                check(refusal { $0.machineID = "linux" } == .moving)
                check(refusal { $0.machineID = "linux"; $0.saved = [] } == .notSaved)
                check(refusal { $0.machineID = "linux"; $0.saved = saved(on: "linux") } == (change == move ? .alreadyThere : nil))
                // It moves back to a machine it was on: that one too names the one it leaves, then itself.
                check(refusal { $0.saved = saved(on: "linux") } == .moving && refusal { $0.saved = saved(on: "mac") } == nil)
                // The machine it left lists it no more.
                check(refusal { $0.channels = []; $0.saved = saved(on: "linux") } == .moving)
                // One of another release answers for itself; only a move needs it to sync.
                let other = Channels()
                other.syncs["mac"] = false
                check(other.refusal(of: change, for: target, by: answers()) == (change == move ? .cannotSync : nil))
                check(other.refusal(of: change, for: target) == (change == move ? .cannotSync : nil))
                // Nothing connected, nothing said in time, or said on a connection that is gone.
                check(refusal { $0.wasConnected = false; $0.isSameConnection = false; $0.channels = nil; $0.saved = nil; $0.runs = nil } == .away)
                check(refusal { $0 = ChannelAnswers() } == .away)
                check(refusal { $0.channels = nil } == .noAnswer && refusal { $0.saved = nil } == .noAnswer)
                check(refusal { $0.isSameConnection = false } == .noAnswer)
                // Only a deletion asks what runs.
                check(refusal { $0.runs = nil } == (change == .delete ? .noAnswer : nil))
                // Deleted, or only not listed for now. One just restored is listed before that is saved.
                check(refusal { $0.isGone = true } == .deleted)
                check(refusal { $0.channels = [listed("other")]; $0.saved = saved(on: "mac", trashed: true) } == .deleted)
                check(refusal { $0.channels = [listed("other")] } == .notThere)
                check(refusal { $0.saved = saved(on: "mac", trashed: true) } == nil)
                // The answers decide, whatever the device last heard.
                let old = Channels()
                old.moving = ["mac"]
                old.working = [nil, 7]
                check(old.refusal(of: change, for: target, by: answers()) == nil)
            }
            // Work under way, which the device had not heard of: only deleting would stop it.
            for runs in [[run("c", main: false, threads: [7])], [run("c", main: true, threads: [3, 7])]] {
                let working = answers { $0.runs = runs }
                check(Channels().refusal(of: .delete, for: target, by: working) == .working)
                check(Channels().refusal(of: .edit, for: target, by: working) == nil)
                check(Channels().refusal(of: move, for: target, by: working) == nil)
            }
        }
        // Another chat's work stops the channel's deletion, not a thread's; another channel's stops neither.
        for run in [run("c", main: true, threads: []), run("c", main: false, threads: [3])] {
            check(Channels().refusal(of: .delete, for: thread, by: answers { $0.runs = [run] }) == nil)
            check(Channels().refusal(of: .delete, for: channel, by: answers { $0.runs = [run] }) == .working)
        }
        let other = answers { $0.runs = [run("other", main: true, threads: [7])] }
        check(Channels().refusal(of: .delete, for: channel, by: other) == nil && Channels().refusal(of: .delete, for: thread, by: other) == nil)

        // Where it can move, in the menu and as it is confirmed: a machine that is online and runs a release
        // that syncs with its own, each as it said on the connection open now.
        func moves(to destination: String = "linux", _ happens: (Channels) -> Void) -> ChannelRefusal? {
            let channels = Channels()
            happens(channels)
            let refusal = channels.refusal(of: .move(to: destination), for: channel)
            check(channels.refusal(of: .move(to: destination), for: channel, by: answers()) == refusal)
            // Nothing else needs the other machine.
            check(channels.refusal(of: .edit, for: channel) == nil && channels.refusal(of: .delete, for: thread) == nil)
            return refusal
        }
        check(moves { _ in } == nil)
        check(moves(to: "mac") { _ in } == .alreadyThere)
        check(moves(to: "removed") { _ in } == .destinationAway)
        check(moves { $0.machines[1] = machine("linux", connection: .offline) } == .destinationAway)
        for id in ["mac", "linux"] {
            check(moves { $0.syncs[id] = false } == .cannotSync)
            check(moves { $0.syncs[id] = nil } == .notKnown)
        }
        check(moves { $0.syncs = ["linux": false] } == .cannotSync)

        // What a menu offers.
        for target in [channel, thread] {
            for change in changes {
                func hint(_ happens: (Channels) -> Void) -> ChannelRefusal? {
                    let channels = Channels()
                    happens(channels)
                    return channels.refusal(of: change, for: target)
                }
                check(hint { $0.gone = [target.conversationID] } == .deleted)
                check(hint { $0.ready = ["linux"] } == .away)
                check(hint { $0.moving = ["mac"] } == .moving && hint { $0.moving = ["linux"] } == .moving)
                // The channel arrived on this machine; the one it left went offline still saying it moves.
                check(hint { $0.owner = "linux"; $0.ready = ["linux"]; $0.moving = ["mac"] } == (change == move ? .alreadyThere : nil))
                check(hint { $0.working = [7] } == (change == .delete ? .working : nil))
            }
        }
        print("Channel permission checks passed")
    }
}
