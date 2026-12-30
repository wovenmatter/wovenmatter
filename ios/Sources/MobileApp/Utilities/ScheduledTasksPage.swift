import SwiftUI
import WovenProtocol

/// A task being created or edited in the form sheet.
struct ScheduledTaskEditing: Identifiable {
    let id = UUID()
    var draft: ScheduleDraft
    var entry: ScheduleEntry? = nil
}

/// The Mac's Scheduled tasks page on a device: every machine's tasks, read
/// from the device's own library (the core lists them, as a Mac's server
/// does). Tasks are added and changed here at any time, and run on a Mac or
/// Linux device, which reads them from its own library.
struct ScheduledTasksPage: View {
    @Bindable var model: MobileModel
    @Environment(\.wovenTheme) private var theme
    @State private var editing: ScheduledTaskEditing?
    /// Switches turned on or off and not yet back from the device's library.
    @State private var switching: [String: Bool] = [:]

    private var store: ScheduledTasksStore { model.app.scheduledTasks }
    private var machines: MachinesStore { model.app.machines }

    var body: some View {
        Group {
            if machines.isConnected {
                list
            } else {
                ScheduledTasksEmptyState(model: model)
            }
        }
        .mobilePageSurface()
        .navigationTitle("Scheduled Tasks")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if machines.isConnected {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        store.clearMutationError()
                        editing = ScheduledTaskEditing(draft: ScheduledTaskTerms.newDraft(model: model))
                    } label: {
                        Image(LucideGlyph.plus.rawValue).renderingMode(.template).frame(minWidth: 44, minHeight: 44)
                    }
                    .accessibilityLabel("New task")
                    .accessibilityIdentifier("scheduled-tasks-new")
                }
            }
        }
        .sheet(item: $editing) { item in
            ScheduledTaskForm(model: model, editing: item).sheetTheme(theme)
        }
        .task { await store.reload() }
        .onAppear { store.clearMutationError() }
        .onChange(of: store.tasks) { _, tasks in
            // A switch's state shows once the device's library has the change.
            for task in tasks where switching[task.id] == task.draft.enabled { switching[task.id] = nil }
        }
    }

    private var list: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                Text("Schedule a task to run once or on repeat.")
                    .font(.subheadline)
                    .foregroundStyle(WovenPalette.mutedForeground)
                    .padding(.horizontal, 10)
                    .padding(.bottom, 10)
                if let error = store.mutationError {
                    Text(error)
                        .font(.footnote)
                        .foregroundStyle(WovenPalette.danger)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.horizontal, 10)
                        .padding(.bottom, 8)
                        .accessibilityIdentifier("scheduled-tasks-error")
                }
                if store.tasks.isEmpty {
                    HomeCaption("No scheduled tasks.")
                        .accessibilityIdentifier("scheduled-tasks-none")
                }
                ForEach(store.tasks) { task in
                    ScheduledTaskRow(model: model, task: task, enabled: switching[task.id] ?? task.draft.enabled) { on in
                        turn(task, on: on)
                    }
                }
            }
            .padding(.horizontal, 8)
            .padding(.top, 8)
            .padding(.bottom, 24)
            .frame(maxWidth: 760)
            .frame(maxWidth: .infinity)
        }
        .scrollIndicators(.never)
        .refreshable { await store.reload() }
    }

    /// Turns a task on or off.
    private func turn(_ task: ScheduleEntry, on: Bool) {
        switching[task.id] = on
        var draft = task.draft
        draft.enabled = on
        Task {
            if !(await store.save(draft, entry: task, detachingFirstOccurrence: false)) { switching[task.id] = nil }
        }
    }
}

/// One task: its agent's logo, its name, its agent and project,
/// when it runs and how its last run went, and its switch.
private struct ScheduledTaskRow: View {
    let model: MobileModel
    let task: ScheduleEntry
    let enabled: Bool
    let turn: (Bool) -> Void
    @ScaledMetric(relativeTo: .body) private var logo: CGFloat = 22
    @ScaledMetric(relativeTo: .body) private var iconColumn: CGFloat = 26

    var body: some View {
        let draft = task.draft
        HStack(spacing: 4) {
            NavigationLink(value: MobileRoute.scheduledTask(task.id)) {
                HStack(alignment: .top, spacing: 12) {
                    AgentIcon(runtime: draft.taskRuntime, size: logo)
                        .frame(width: iconColumn)
                        .padding(.top, 1)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(draft.title).font(.body).lineLimit(2)
                        Text(ScheduledTaskTerms.place(task, model: model))
                            .font(.caption).foregroundStyle(WovenPalette.mutedForeground).lineLimit(1)
                        Text(ScheduledTaskTerms.timing(task, enabled: enabled))
                            .font(.caption).foregroundStyle(WovenPalette.mutedForeground).lineLimit(2)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .foregroundStyle(WovenPalette.foreground)
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
                .frame(minHeight: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(HomeRowButtonStyle())
            .accessibilityElement(children: .combine)
            .accessibilityValue(enabled ? "On" : "Off")
            .accessibilityIdentifier("scheduled-task-\(task.id)")
            Toggle(draft.title, isOn: Binding(get: { enabled }, set: turn))
                .labelsHidden()
                .tint(WovenPalette.primary)
                .disabled(model.app.scheduledTasks.isSaving)
                .frame(minWidth: 60, minHeight: 44)
                .accessibilityLabel("\(draft.title) on")
                .accessibilityIdentifier("scheduled-task-switch-\(task.id)")
                .padding(.trailing, 6)
        }
    }
}

/// With no machine connected: what scheduled tasks are, that they run on a
/// Mac, and the way to connect one.
private struct ScheduledTasksEmptyState: View {
    let model: MobileModel

    var body: some View {
        ScrollView {
            VStack(spacing: 0) {
                ZStack {
                    Circle().fill(WovenPalette.primaryFill).frame(width: 64, height: 64)
                    LucideIcon(glyph: .calendarClock, size: 26).foregroundStyle(WovenPalette.primaryForeground)
                }
                .accessibilityHidden(true)
                Text("Scheduled tasks")
                    .font(.title3.weight(.semibold))
                    .padding(.top, 18)
                Text("A scheduled task sends a prompt to one of your agents at a time you choose, once or on repeat. Tasks run on your Mac or Linux device; connect one to see its tasks and add new ones here.")
                    .font(.callout)
                    .foregroundStyle(WovenPalette.mutedForeground)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: 360)
                    .padding(.top, 8)
                Button("Connect a device") { model.openConnect() }
                    .buttonStyle(WovenPrimaryButtonStyle())
                    .padding(.top, 22)
                    .accessibilityIdentifier("scheduled-tasks-connect-mac")
            }
            .padding(.horizontal, 28)
            .padding(.vertical, 48)
            .frame(maxWidth: .infinity)
        }
        .defaultScrollAnchor(.center)
        .accessibilityIdentifier("scheduled-tasks-empty-state")
    }
}

/// How the Scheduled Tasks pages name devices, agents and projects.
@MainActor
enum ScheduledTaskTerms {
    /// The Macs and Linux devices a task in `project` can run on: those it has a folder on, or every one.
    static func machines(of project: ProjectRecord?, model: MobileModel) -> [String] {
        let ids = model.app.machines.connectedMachines.map(\.id)
        return project.map { project in ids.filter(project.machineIDs.contains) } ?? ids
    }

    static func machineName(_ id: String, model: MobileModel) -> String {
        model.app.machines.machine(id: id)?.name ?? "Unavailable device"
    }

    /// "Codex · Website": its agent and its project.
    static func place(_ task: ScheduleEntry, model: MobileModel) -> String {
        [task.draft.taskRuntime.displayName, projectName(task.draft.projectID, model: model)].joined(separator: " · ")
    }

    /// When it runs, how it repeats, and how its last run went, as the Mac lists them.
    static func timing(_ task: ScheduleEntry, enabled: Bool) -> String {
        let draft = task.draft
        let zone = TimeZone(identifier: draft.timeZone) ?? .current
        var parts = [draft.startsAt.formatted(Date.FormatStyle(date: .abbreviated, time: .shortened, timeZone: zone))]
        if let recurrence = draft.recurrence { parts.append(recurrence.taskLabel) }
        if let status = task.lastRunLabel { parts.append(status) }
        if !enabled { parts.append("Off") }
        return parts.joined(separator: " · ")
    }

    static func projectName(_ id: String?, model: MobileModel) -> String {
        guard let id, !id.isEmpty else { return "All projects" }
        return model.app.workspace.project(id: id)?.name ?? "Unavailable project"
    }

    /// The agents a machine has, as its Agents list them; every agent while it has not said.
    static func agents(on machineID: String, model: MobileModel) -> [AgentRuntimeKind] {
        let installed = model.app.workspace.agents(on: machineID).map(\.runtimeKind)
        return installed.isEmpty ? AgentRuntimeKind.presentationOrder : installed
    }

    /// A new task on the first online device, else the first, with its first agent, an hour from now.
    static func newDraft(model: MobileModel) -> ScheduleDraft {
        let machines = model.app.machines.connectedMachines
        let machineID = (machines.first(where: \.isOnline) ?? machines.first)?.id ?? ""
        let runtime = machineID.isEmpty ? AgentRuntimeKind.codex : agents(on: machineID, model: model).first ?? .codex
        return ScheduleDraft(machineID: machineID, kind: .task, title: "", runtime: runtime.runtime,
                             startsAt: Date().addingTimeInterval(3_600))
    }

    /// Who wrote an entry: the person, or the agent's chat.
    static func author(_ sessionID: String?, model: MobileModel) -> String {
        guard let sessionID else { return "You" }
        if let chat = model.app.workspace.channelChat(author: sessionID) { return "Channel · \(chat.title)" }
        guard let session = model.app.workspace.conversation(id: sessionID) else { return "Agent" }
        return "\(session.runtimeKind?.displayName ?? "Agent") · \(session.title)"
    }
}
