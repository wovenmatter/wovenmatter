import SwiftUI
import WovenProtocol

/// The pages Scheduled Tasks pushes onto its stack.
enum ScheduledTasksRoute: Hashable {
    /// One task, by its entry's id.
    case task(String)
}

/// A task being created or edited in the form sheet.
struct ScheduledTaskEditing: Identifiable {
    let id = UUID()
    var draft: ScheduleDraft
    var entry: ScheduleEntry? = nil
}

/// The Mac's Scheduled tasks page on a device: every machine's tasks, read
/// from the device's own library (the core lists them, as a Mac's server
/// does), with last runs from each machine while it is connected. A task
/// runs on its machine, so it is changed there: a task whose machine is
/// offline is listed but cannot be changed. New tasks are made on a
/// connected machine.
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
                    .disabled(ScheduledTaskTerms.onlineMachines(model).isEmpty)
                    .accessibilityLabel("New task")
                    .accessibilityIdentifier("scheduled-tasks-new")
                }
            }
        }
        .navigationDestination(for: ScheduledTasksRoute.self) { route in
            switch route {
            case .task(let id): ScheduledTaskPage(model: model, taskID: id)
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
                    FolderCaption("No scheduled tasks.")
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

    /// Turns a task on or off on its machine.
    private func turn(_ task: ScheduleEntry, on: Bool) {
        switching[task.id] = on
        var draft = task.draft
        draft.enabled = on
        Task {
            if !(await store.save(draft, entry: task, detachingFirstOccurrence: false)) { switching[task.id] = nil }
        }
    }
}

/// One task: its agent's logo, its name, the agent and machine it runs on,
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
        let changeable = ScheduledTaskTerms.isChangeable(task, model: model)
        HStack(spacing: 4) {
            NavigationLink(value: ScheduledTasksRoute.task(task.id)) {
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
            .buttonStyle(FolderRowButtonStyle())
            .accessibilityElement(children: .combine)
            .accessibilityValue(enabled ? "On" : "Off")
            .accessibilityIdentifier("scheduled-task-\(task.id)")
            Toggle(draft.title, isOn: Binding(get: { enabled }, set: turn))
                .labelsHidden()
                .tint(WovenPalette.primary)
                .disabled(!changeable || model.app.scheduledTasks.isSaving)
                .frame(minWidth: 60, minHeight: 44)
                .accessibilityLabel("\(draft.title) on")
                .accessibilityHint(changeable ? "" : ScheduledTaskTerms.offlineReason(task, model: model))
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
                Text("A scheduled task sends a prompt to one of your agents at a time you choose, once or on repeat. Tasks run on your Mac or another of your machines; connect one to see its tasks and add new ones here.")
                    .font(.callout)
                    .foregroundStyle(WovenPalette.mutedForeground)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: 360)
                    .padding(.top, 8)
                Button("Connect your Mac") { model.openSettings(.connectMachine) }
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

/// How the Scheduled Tasks pages name machines, agents and folders, and
/// whether a task can be changed now.
@MainActor
enum ScheduledTaskTerms {
    /// The connected machines that are online, where a task can be made.
    static func onlineMachines(_ model: MobileModel) -> [Machine] {
        model.app.machines.connectedMachines.filter(\.isOnline)
    }

    static func machineName(_ id: String, model: MobileModel) -> String {
        model.app.machines.machine(id: id)?.name ?? "Unavailable machine"
    }

    /// A task is changed by the machine that runs it, while it is online.
    static func isChangeable(_ task: ScheduleEntry, model: MobileModel) -> Bool {
        model.app.machines.machine(id: task.machineID)?.isOnline == true
    }

    static func offlineReason(_ task: ScheduleEntry, model: MobileModel) -> String {
        "\(machineName(task.machineID, model: model)) is offline. A task is changed on the machine that runs it, so this one can be changed when it is back."
    }

    /// "Codex · Studio", with "Offline" while that machine is.
    static func place(_ task: ScheduleEntry, model: MobileModel) -> String {
        var parts = [task.draft.taskRuntime.displayName, machineName(task.machineID, model: model)]
        if !isChangeable(task, model: model) { parts.append("Offline") }
        return parts.joined(separator: " · ")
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

    static func folderName(_ id: String?, model: MobileModel) -> String {
        guard let id, !id.isEmpty else { return "All workspaces" }
        return model.app.workspace.folder(id: id)?.name ?? "Unavailable folder"
    }

    /// The agents a machine has, as its Agents list them; every agent while it has not said.
    static func agents(on machineID: String, model: MobileModel) -> [AgentRuntimeKind] {
        let installed = model.app.workspace.agents(on: machineID).map(\.runtimeKind)
        return installed.isEmpty ? AgentRuntimeKind.presentationOrder : installed
    }

    /// A new task on the first online machine, with its first agent, an hour from now.
    static func newDraft(model: MobileModel) -> ScheduleDraft {
        let machineID = onlineMachines(model).first?.id ?? ""
        let runtime = machineID.isEmpty ? AgentRuntimeKind.codex : agents(on: machineID, model: model).first ?? .codex
        return ScheduleDraft(machineID: machineID, kind: .task, title: "", runtime: runtime.runtime,
                             startsAt: Date().addingTimeInterval(3_600))
    }

    /// Who wrote an entry: the person, or the agent's chat.
    static func author(_ sessionID: String?, model: MobileModel) -> String {
        guard let sessionID else { return "You" }
        guard let session = model.app.workspace.conversation(id: sessionID) else { return "Agent" }
        return "\(session.runtimeKind?.displayName ?? "Agent") · \(session.title)"
    }
}
