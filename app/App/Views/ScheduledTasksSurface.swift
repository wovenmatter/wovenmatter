import SwiftUI
import WovenProtocol

struct ScheduledTasksSurface: View {
    let model: ApplicationModel
    let onOpenSession: (String) -> Void
    @State private var selection: ScheduledTaskSelection?
    /// The task whose sessions show in place of the list.
    @State private var sessionsOf: String?

    var body: some View {
        Group {
            if let id = sessionsOf, let task = model.scheduledTasks.tasks.first(where: { $0.id == id }) {
                ScheduledTaskSessionsPage(model: model, task: task, onBack: { sessionsOf = nil },
                                          onOpenSession: onOpenSession)
            } else {
                taskList
            }
        }
        .sheet(item: $selection) { item in
            ScheduledTaskSheet(model: model, selection: item, onOpenSession: onOpenSession,
                               onShowSessions: { sessionsOf = $0 })
        }
    }

    private var taskList: some View {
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
            if task.startsNewSessions {
                if task.lastRunSessionID != nil {
                    Button("Show recent sessions") { sessionsOf = task.id }.buttonStyle(WovenQuietButtonStyle())
                }
            } else if let id = task.lastRunSessionID, model.workspace.conversation(id: id) != nil {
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

    /// Each run starts a session of its own.
    var startsNewSessions: Bool { draft.recurrence != nil && draft.newSessionEachRun }

    /// The sessions it started that are not in Trash, newest first. A run from
    /// before sessions named their task is known only as the latest run.
    @MainActor func sessions(in workspace: WorkspaceStore) -> [WorkspaceConversationRecord] {
        let all = workspace.workspaceOverview?.conversations ?? []
        var found = all.filter { $0.scheduleID == id }
        if let latest = lastRunSessionID, !found.contains(where: { $0.id == latest }),
           let session = all.first(where: { $0.id == latest }) {
            found.append(session)
        }
        return found.sorted { ($0.createdAt ?? .distantPast, $0.id) > ($1.createdAt ?? .distantPast, $1.id) }
    }
}

/// The sessions a scheduled task started, one per run, each opening its chat.
private struct ScheduledTaskSessionsPage: View {
    let model: ApplicationModel
    let task: ScheduleEntry
    let onBack: () -> Void
    let onOpenSession: (String) -> Void

    var body: some View {
        let sessions = task.sessions(in: model.workspace)
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 8) {
                SettingsBackButton(title: "Scheduled tasks", action: onBack)
                Text(task.draft.title).font(.system(size: 22, weight: .semibold)).lineLimit(2)
                Text("Recent sessions, newest first. Each run starts a new session.")
                    .font(.system(size: 12)).foregroundStyle(WovenPalette.mutedForeground)
            }.frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 32).padding(.top, 40).padding(.bottom, 20)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 2) {
                    if sessions.isEmpty {
                        Text("No sessions.")
                            .font(.system(size: 13)).foregroundStyle(WovenPalette.mutedForeground)
                    }
                    ForEach(sessions) { session in row(session) }
                }.frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 24).padding(.bottom, 32)
            }.scrollIndicators(.never)
        }
    }

    private func row(_ session: WorkspaceConversationRecord) -> some View {
        Button { onOpenSession(session.id) } label: {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(session.title.isEmpty ? task.draft.title : session.title)
                        .font(.system(size: 13, weight: .medium)).lineLimit(1)
                    Text(detail(session))
                        .font(.system(size: 12)).foregroundStyle(WovenPalette.mutedForeground).lineLimit(1)
                }
                Spacer(minLength: 0)
                LucideIcon(glyph: .chevronDown, size: 12).rotationEffect(.degrees(-90))
                    .foregroundStyle(WovenPalette.mutedForeground)
            }.padding(.horizontal, 8).padding(.vertical, 8).contentShape(Rectangle())
        }.buttonStyle(ScheduledTaskSessionRowStyle())
    }

    private func detail(_ session: WorkspaceConversationRecord) -> String {
        var parts: [String] = []
        if let started = session.createdAt { parts.append(started.formatted(date: .abbreviated, time: .shortened)) }
        parts.append(ScheduledTaskFields.machineName(session.machineID, in: model))
        switch session.activity {
        case .working: parts.append("Running")
        case .blocked: parts.append("Waiting for you")
        case .failed: parts.append("Failed")
        case .idle: break
        }
        return parts.joined(separator: " · ")
    }
}

private struct ScheduledTaskSessionRowStyle: ButtonStyle {
    @Environment(\.wovenTheme) private var theme
    @State private var isHovering = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .background(
                configuration.isPressed ? theme.palette.themeStrong : isHovering ? theme.palette.themeWhisper : .clear,
                in: RoundedRectangle(cornerRadius: WovenMetrics.controlRadius, style: .continuous))
            .onHover { isHovering = $0 }
    }
}
