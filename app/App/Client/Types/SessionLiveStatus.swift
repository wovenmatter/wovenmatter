import Foundation
import Observation
import WovenProtocol

/// When a session's running turn last showed output, by this Mac's clock; nil
/// while no turn runs. One per session, apart from the overview, so only the
/// views that show it are drawn again as it moves (`WorkspaceStore.liveOutput`).
@MainActor
@Observable
final class LiveOutput {
    var at: Date?

    init(at: Date?) {
        self.at = at
    }
}

/// What a chat is doing, in the words its row and its turn's header use.
enum SessionLiveStatus {
    /// A running turn this long without output says so.
    static let quietAfter: TimeInterval = 60

    /// What it waits on: "Waiting on 2 subagents", "Waiting on timer", "Waiting on wake-up".
    static func waitingText(_ waiting: SessionWaiting) -> String {
        switch waiting.kind {
        case .subagents:
            let count = waiting.count ?? 1
            return count == 1 ? "Waiting on 1 subagent" : "Waiting on \(count) subagents"
        case .timer:
            return "Waiting on timer"
        case .wakeUp:
            return "Waiting on wake-up"
        }
    }

    /// The running turn has shown nothing for `quietAfter` or longer.
    static func isQuiet(lastOutput: Date?, now: Date) -> Bool {
        guard let lastOutput else { return false }
        return now.timeIntervalSince(lastOutput) >= quietAfter
    }

    /// How long ago the last output came, as a row's time: "now" within ten
    /// seconds, then "45s", "4m", "1h 3m", "2d".
    static func since(_ interval: TimeInterval) -> String {
        let seconds = max(0, Int(interval))
        switch seconds {
        case ..<10: return "now"
        case ..<60: return "\(seconds)s"
        case ..<3_600: return "\(seconds / 60)m"
        case ..<86_400:
            let minutes = seconds % 3_600 / 60
            return minutes == 0 ? "\(seconds / 3_600)h" : "\(seconds / 3_600)h \(minutes)m"
        default: return "\(seconds / 86_400)d"
        }
    }
}
