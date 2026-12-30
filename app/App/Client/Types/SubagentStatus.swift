import Foundation
import WovenProtocol

/// Where a subagent stands, as its card and the overview show it: its
/// owner's run state while a turn runs, else as its synced transcript shows
/// (`Session.subagent`), as `read_session` tells its parent: working while
/// it is not done (its own subagents work for it, or it goes on where it
/// moved), else how its newest turn ended.
enum SubagentStatus: Equatable {
    case working, approval, input, done, failed, stopped

    /// Nil while it is idle on a machine out of reach, or has ended no turn.
    init?(_ chat: WorkspaceConversationRecord, reachable: Bool) {
        switch chat.activity {
        case .working: self = .working
        case .blocked: self = chat.awaiting == .approval ? .approval : .input
        case .failed: self = .failed
        case .idle:
            guard reachable else { return nil }
            if chat.subagent?.working == true {
                self = .working
                return
            }
            switch chat.subagent?.outcome {
            case .finished?: self = .done
            case .failed?: self = .failed
            case .stopped?, .interrupted?: self = .stopped
            default: return nil
            }
        }
    }

    var label: String {
        switch self {
        case .working: "Working"
        case .approval: "Needs approval"
        case .input: "Needs input"
        case .done: "Done"
        case .failed: "Failed"
        case .stopped: "Stopped"
        }
    }

    /// It waits on the person, or its parent.
    var waits: Bool { self == .approval || self == .input }
    /// A turn of it runs.
    var runs: Bool { self == .working || waits }
}
