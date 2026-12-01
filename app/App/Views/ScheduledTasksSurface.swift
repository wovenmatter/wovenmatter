import SwiftUI
import WovenProtocol

struct ScheduledTasksSurface: View {
    let model: ApplicationModel
    let onOpenSession: (String) -> Void
    @State private var selection: ScheduledTaskSelection?

    var body: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 16) {
                HStack(spacing: 12) {
                    LucideIcon(glyph: .calendarClockControl, size: 18)
                        .foregroundStyle(WovenPalette.primary).frame(width: 36, height: 36)
                        .background(WovenPalette.muted)
                        .clipShape(RoundedRectangle(cornerRadius: WovenMetrics.controlRadius))
                    Text("Scheduled tasks").font(.system(size: 22, weight: .semibold))
                }
                HStack(alignment: .top) {
                    Text("Schedule a task to run once or on repeat.")
                        .font(.system(size: 12)).foregroundStyle(WovenPalette.mutedForeground)
                    Spacer()
                    Button("New task") {
                        model.scheduledTasks.clearMutationError()
                        selection = ScheduledTaskSelection(draft: ScheduleDraft(
                            machineID: model.thisMachineID ?? "", kind: .task, title: "", runtime: .codex,
                            startsAt: Date().addingTimeInterval(3_600)))
                    }.buttonStyle(WovenPrimaryButtonStyle())
                }
            }.padding(.horizontal, 32).padding(.top, 48).padding(.bottom, 20)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 20) {
                    if model.scheduledTasks.tasks.isEmpty {
                        Text("No scheduled tasks.")
                            .font(.system(size: 13)).foregroundStyle(WovenPalette.mutedForeground)
                    }
                    ForEach(model.scheduledTasks.tasks) { task in taskRow(task) }
                    if let error = model.scheduledTasks.mutationError {
                        Text(error).font(.system(size: 12)).foregroundStyle(WovenPalette.danger)
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 32).padding(.bottom, 32)
            }.scrollIndicators(.never)
        }
        .sheet(item: $selection) { item in
            ScheduledTaskSheet(model: model, selection: item, onOpenSession: onOpenSession)
        }
    }

    private func taskRow(_ task: ScheduleEntry) -> some View {
        let draft = task.draft
        return VStack(alignment: .leading, spacing: 10) {
            Button {
                model.scheduledTasks.clearMutationError()
                selection = ScheduledTaskSelection(draft: draft, entry: task)
            } label: {
                VStack(alignment: .leading, spacing: 5) {
                    Text(draft.title).font(.system(size: 14, weight: .semibold))
                    Text(draft.taskRuntime.displayName)
                        .font(.system(size: 12)).foregroundStyle(WovenPalette.mutedForeground)
                }.frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
            }.buttonStyle(.plain)
            HStack(spacing: 12) {
                Text(draft.startsAt.formatted(date: .abbreviated, time: .shortened))
                if let recurrence = draft.recurrence { Text(recurrence.taskLabel) }
                if let status = task.lastRunLabel { Text(status) }
            }.font(.system(size: 12)).foregroundStyle(WovenPalette.mutedForeground)
            Text(draft.prompt).font(.system(size: 13)).lineLimit(2)
            if let id = task.lastRunSessionID, model.workspace.conversation(id: id) != nil {
                Button("Open session") { onOpenSession(id) }.buttonStyle(WovenQuietButtonStyle())
            }
        }.padding(.vertical, 8)
    }
}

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
