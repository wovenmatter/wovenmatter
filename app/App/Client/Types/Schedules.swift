import Foundation
import WovenProtocol

// How the Scheduled tasks pages word a task, on the Mac and on a device.

extension ScheduleDraft {
    var taskRuntime: AgentRuntimeKind { runtime.flatMap(AgentRuntimeKind.init(runtime:)) ?? .codex }

    static func taskSessionModeLabel(_ newSessionEachRun: Bool) -> String {
        newSessionEachRun ? "New session each time" : "Same session"
    }
}

extension Recurrence {
    var taskLabel: String {
        guard interval == 1 else { return "Every \(interval) \(unit.rawValue)s" }
        return switch unit {
        case .minute: "Every minute"
        case .hour: "Hourly"
        case .day: "Daily"
        case .week: "Weekly"
        case .month: "Monthly"
        }
    }
}

extension ScheduleEntry {
    var lastRunLabel: String? {
        guard let state, state.lastFiredAt != nil else { return nil }
        return state.lastError == nil ? "Completed" : "Failed"
    }

    var lastRunSessionID: String? {
        guard let state, state.lastFiredAt != nil else { return nil }
        return state.lastSessionID ?? draft.sessionID
    }
}
