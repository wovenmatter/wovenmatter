import Foundation
import WovenProtocol

/// Whether a channel or thread can be changed is asked again as the change is made, not remembered from
/// when its menu opened.
@main
@MainActor
struct ChannelPermissionTests {
    /// Channel `c` on `mac`, with thread 7; the machines and the channel change as another device's would.
    final class Channels: ChannelConditions {
        var machines = [ChannelPermissionTests.machine("mac"), ChannelPermissionTests.machine("linux")]
        var owner: String? = "mac"
        var isLive = true, isMoving = false
        var gone: Set<Int?> = [], working: Set<Int?>? = []
        /// What each machine said as it connected; none for one that has not yet.
        var syncs: [String: Bool] = ["mac": true, "linux": true]

        func machine(_ id: String?) -> Machine? { machines.first { $0.id == id } }
        func machineID(of channelID: String) -> String? { owner }
        func isLive(_ channelID: String) -> Bool { isLive }
        func isMoving(_ channelID: String) -> Bool { isMoving }
        func isGone(_ target: ChannelTarget) -> Bool { gone.contains(nil) || gone.contains(target.conversationID) }
        func isWorking(_ target: ChannelTarget) -> Bool? {
            working.map { target.conversationID == nil ? !$0.isEmpty : $0.contains(target.conversationID) }
        }
        func syncs(_ machineID: String) -> Bool? { syncs[machineID] }
    }

    static func machine(_ id: String, connection: MachineConnectionState = .online) -> Machine {
        Machine(id: id, name: id, ownName: id, platform: .mac, isThisMachine: false, connection: connection, runtimes: [])
    }

    static func check(_ passed: Bool, line: UInt = #line) { precondition(passed, "line \(line)") }

    static func main() {
        let channel = ChannelTarget(machineID: "mac", channelID: "c")
        let thread = ChannelTarget(machineID: "mac", channelID: "c", conversationID: 7)
        let move = ChannelChange.move(to: "linux")

        // Where it can move: a machine that is online and runs a release that syncs with its own.
        var channels = Channels()
        check(channels.refusal(of: move, for: channel) == nil)
        check(channels.refusal(of: .move(to: "mac"), for: channel) == .alreadyThere)
        check(channels.refusal(of: .move(to: "removed"), for: channel) == .destinationAway)
        channels.syncs["linux"] = false
        check(channels.refusal(of: move, for: channel) == .cannotSync)
        channels.syncs["linux"] = true
        channels.machines[1] = machine("linux", connection: .offline)
        check(channels.refusal(of: move, for: channel) == .destinationAway)
        channels = Channels()
        channels.syncs["mac"] = false
        check(channels.refusal(of: move, for: channel) == .cannotSync)
        // Nothing else needs the other machine.
        check(channels.refusal(of: .edit, for: channel) == nil && channels.refusal(of: .delete, for: thread) == nil)

        // Allowed as the menu opens; then something changes while a prompt or question is open.
        for target in [channel, thread] {
            func refusal(of change: ChannelChange, after happens: (Channels) -> Void) -> ChannelRefusal? {
                channels = Channels()
                check(channels.refusal(of: change, for: target) == nil)
                happens(channels)
                return channels.refusal(of: change, for: target)
            }
            for change in [ChannelChange.edit, .delete, move] {
                check(refusal(of: change) { $0.isMoving = true } == .moving)
                check(refusal(of: change) { $0.isLive = false } == .away)
                check(refusal(of: change) { $0.gone = [target.conversationID] } == .deleted)
            }
            // Work that began: only deleting would stop it.
            check(refusal(of: .delete) { $0.working = [7] } == .working)
            check(refusal(of: .edit) { $0.working = [7] } == nil && refusal(of: move) { $0.working = [7] } == nil)
            // The move ended: the channel's new machine makes the change, and has it already.
            check(refusal(of: .edit) { $0.owner = "linux" } == nil && refusal(of: .delete) { $0.owner = "linux" } == nil)
            check(refusal(of: move) { $0.owner = "linux" } == .alreadyThere)
            check(refusal(of: move) { $0.syncs["linux"] = false } == .cannotSync)

            // A machine reconnected and has not said yet whether it syncs or what runs there: neither reads
            // as a yes, though the machine shows online, and each is allowed once it is known.
            for reconnected in ["mac", "linux"] {
                check(refusal(of: move) { $0.syncs[reconnected] = nil } == .notKnown)
                channels.syncs[reconnected] = false
                check(channels.refusal(of: move, for: target) == .cannotSync)
                channels.syncs[reconnected] = true
                check(channels.refusal(of: move, for: target) == nil)
            }
            check(refusal(of: .delete) { $0.working = nil } == .notKnown)
            check(channels.refusal(of: .edit, for: target) == nil && channels.refusal(of: move, for: target) == nil)
            channels.working = [7]
            check(channels.refusal(of: .delete, for: target) == .working)
            channels.working = []
            check(channels.refusal(of: .delete, for: target) == nil)
        }
        // One that can't sync says so, whether or not the other is known yet.
        channels = Channels()
        channels.syncs = ["linux": false]
        check(channels.refusal(of: move, for: channel) == .cannotSync)
        // Another chat's work stops neither a thread's deletion nor, once it is over, the channel's.
        channels = Channels()
        channels.working = [nil]
        check(channels.refusal(of: .delete, for: thread) == nil && channels.refusal(of: .delete, for: channel) == .working)
        channels.working = []
        check(channels.refusal(of: .delete, for: channel) == nil)
        print("Channel permission checks passed")
    }
}
