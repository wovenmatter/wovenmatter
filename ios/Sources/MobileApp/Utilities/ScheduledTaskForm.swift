import SwiftUI
import WovenProtocol

/// Adds a task, or edits one, with the Mac task sheet's fields: when it
/// starts and repeats, its description, then the project, device, agent,
/// directory and session choices it runs with, and its prompt. The models,
/// thinking levels and access modes are read from the agent on that device.
/// It is saved in this device's library, whichever device runs it.
struct ScheduledTaskForm: View {
    let model: MobileModel
    let editing: ScheduledTaskEditing
    @Environment(\.dismiss) private var dismiss
    @State private var draft: ScheduleDraft
    @State private var scope: EditScope = .series
    @State private var options: SessionSettings?
    @State private var loadingOptions = false
    @State private var optionsError: String?
    @State private var refreshID = 0

    private enum EditScope: CaseIterable {
        case series, firstOccurrence
    }

    init(model: MobileModel, editing: ScheduledTaskEditing) {
        self.model = model
        self.editing = editing
        _draft = State(initialValue: editing.draft)
    }

    private var store: ScheduledTasksStore { model.app.scheduledTasks }
    private var isSeries: Bool { editing.entry != nil && editing.draft.recurrence != nil }
    private var timeZone: TimeZone { TimeZone(identifier: draft.timeZone) ?? .current }

    private var canSave: Bool {
        let title = draft.title.trimmingCharacters(in: .whitespacesAndNewlines)
        let prompt = draft.prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        return !store.isSaving && !draft.machineID.isEmpty
            && !title.isEmpty && title.utf8.count <= 4_096 && draft.details.utf8.count <= 65_536
            && !prompt.isEmpty && prompt.utf8.count <= 65_536 && draft.startsAt.timeIntervalSince1970.isFinite
            && TimeZone(identifier: draft.timeZone) != nil
            && (draft.recurrence.map { (1...10_000).contains($0.interval) } ?? true)
            && (draft.directory.map { $0.hasPrefix("/") && !$0.contains("\0") && $0.utf8.count <= 4_096 } ?? true)
    }

    var body: some View {
        NavigationStack {
            List {
                schedule
                session
                prompt
                if let error = store.mutationError {
                    Section { SettingsCaption(error, isError: true).accessibilityIdentifier("scheduled-task-form-error") }
                }
            }
            .listSectionSpacing(.compact)
            .scrollDismissesKeyboard(.interactively)
            .mobilePageSurface()
            .navigationTitle(editing.entry == nil ? "Add task" : "Edit task")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        store.clearMutationError()
                        dismiss()
                    }
                    .disabled(store.isSaving)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(store.isSaving ? "Saving…" : "Save", action: save)
                        .disabled(!canSave)
                        .accessibilityIdentifier("scheduled-task-save")
                }
            }
        }
        .interactiveDismissDisabled(store.isSaving)
        .task(id: optionsKey + "|" + String(refreshID)) { await loadOptions() }
    }

    // MARK: When

    @ViewBuilder private var schedule: some View {
        Section {
            if isSeries {
                WovenSegmentedSelector(options: EditScope.allCases, selection: $scope) {
                    $0 == .series ? "Entire series" : "Detach first occurrence"
                }
                .settingsFieldRow()
                .onChange(of: scope) { _, scope in
                    draft.startsAt = editing.draft.startsAt
                    draft.recurrence = scope == .series ? editing.draft.recurrence : nil
                }
            }
            TextField("Task title", text: $draft.title)
                .wovenInput()
                .settingsFieldRow()
                .accessibilityIdentifier("scheduled-task-title")
            DatePicker("Starts", selection: $draft.startsAt, displayedComponents: [.date, .hourAndMinute])
                .environment(\.timeZone, timeZone)
                .frame(minHeight: 44)
                .settingsRow()
            Picker("Time zone", selection: $draft.timeZone) {
                ForEach(Array(Set(TimeZone.knownTimeZoneIdentifiers + [draft.timeZone])).sorted(), id: \.self) { zone in
                    Text(zone.replacingOccurrences(of: "_", with: " ")).tag(zone)
                }
            }
            .pickerStyle(.navigationLink)
            .settingsRow()
            if scope == .series {
                Toggle("Repeat", isOn: Binding(get: { draft.recurrence != nil },
                                               set: { draft.recurrence = $0 ? Recurrence(unit: .week) : nil }))
                    .tint(WovenPalette.primary)
                    .frame(minHeight: 44)
                    .settingsRow()
                    .accessibilityIdentifier("scheduled-task-repeat")
                if draft.recurrence != nil {
                    HStack(spacing: 12) {
                        Text("Every")
                        TextField("Interval", value: Binding(get: { draft.recurrence?.interval ?? 1 },
                                                             set: { draft.recurrence?.interval = $0 }), format: .number)
                            .keyboardType(.numberPad)
                            .multilineTextAlignment(.center)
                            .frame(width: 64)
                            .wovenInput()
                            .frame(width: 64)
                        Picker("Repeat unit", selection: Binding(get: { draft.recurrence?.unit ?? .week },
                                                                 set: { draft.recurrence?.unit = $0 })) {
                            ForEach(Recurrence.Unit.allCases, id: \.self) { unit in
                                Text(unit.rawValue.capitalized + "s").tag(unit)
                            }
                        }
                        .labelsHidden()
                        .pickerStyle(.menu)
                        Spacer(minLength: 0)
                    }
                    .frame(minHeight: 44)
                    .settingsRow()
                }
            }
            TextField("Optional description", text: $draft.details, axis: .vertical)
                .lineLimit(2...6)
                .padding(.vertical, 10)
                .wovenInput()
                .settingsFieldRow()
        }
    }

    // MARK: Session

    @ViewBuilder private var session: some View {
        Section {
            Picker("Project", selection: project) {
                ForEach(projectOptions, id: \.self) { id in
                    Text(ScheduledTaskTerms.projectName(id, model: model)).tag(id)
                }
            }
            .pickerStyle(.menu)
            .frame(minHeight: 44)
            .settingsRow()
            .accessibilityIdentifier("scheduled-task-project")
            Picker("Preferred device", selection: machine) {
                ForEach(machineOptions, id: \.self) { id in
                    Text(ScheduledTaskTerms.machineName(id, model: model)).tag(id)
                }
            }
            .pickerStyle(.menu)
            .frame(minHeight: 44)
            .settingsRow()
            .accessibilityIdentifier("scheduled-task-machine")
            Picker("Agent", selection: Binding(get: { draft.taskRuntime }, set: { if $0 != draft.taskRuntime { changeAgent($0) } })) {
                ForEach(agentOptions, id: \.self) { kind in Text(kind.displayName).tag(kind) }
            }
            .pickerStyle(.menu)
            .frame(minHeight: 44)
            .settingsRow()
            .accessibilityIdentifier("scheduled-task-agent")
            TextField("Working directory", text: choice(\.directory))
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .font(.body.monospaced())
                .wovenInput()
                .settingsFieldRow()
            if draft.recurrence != nil {
                Picker("Send each occurrence to", selection: $draft.newSessionEachRun) {
                    ForEach([false, true], id: \.self) { Text(ScheduleDraft.taskSessionModeLabel($0)).tag($0) }
                }
                .pickerStyle(.menu)
                .frame(minHeight: 44)
                .settingsRow()
            }
        } header: {
            SettingsHeader(title: "Session")
        }
        Section {
            optionPicker("Model", selection: choice(\.model), choices: options?.selectableModels ?? [],
                         names: options?.modelOptionMetadata ?? [:])
            optionPicker("Thinking level", selection: choice(\.thinking), choices: options?.selectableThinkingLevels ?? [],
                         names: options?.thinkingOptionMetadata ?? [:])
            optionPicker("Access", selection: choice(\.permission), choices: options?.permissionOptions ?? [],
                         names: options?.permissionOptionMetadata ?? [:])
            if let optionsError { SettingsCaption(optionsError, isError: true) }
        } header: {
            HStack {
                SettingsHeader(title: "Session settings")
                Spacer()
                if loadingOptions { ProgressView().controlSize(.small) }
                Button("Refresh") { refreshID += 1 }
                    .font(.subheadline.weight(.medium))
                    .frame(minHeight: 44)
                    .disabled(loadingOptions)
            }
            .textCase(nil)
        }
    }

    private var prompt: some View {
        Section {
            TextField("What the agent should do", text: $draft.prompt, axis: .vertical)
                .lineLimit(4...12)
                .padding(.vertical, 10)
                .wovenInput()
                .settingsFieldRow()
                .accessibilityLabel("Scheduled task prompt")
                .accessibilityIdentifier("scheduled-task-prompt")
        } header: {
            SettingsHeader(title: "Prompt")
        }
    }

    private func optionPicker(_ title: String, selection: Binding<String>, choices: [String],
                              names: [String: SessionOptionMetadata]) -> some View {
        let current = selection.wrappedValue
        let all = [""] + choices + (current.isEmpty || choices.contains(current) ? [] : [current])
        return Picker(title, selection: selection) {
            ForEach(all, id: \.self) { id in
                Text(id.isEmpty ? "Agent default" : names[id]?.name ?? id).tag(id)
            }
        }
        .pickerStyle(.menu)
        .frame(minHeight: 44)
        .disabled(loadingOptions)
        .settingsRow()
    }

    // MARK: Choices

    private func choice(_ key: WritableKeyPath<ScheduleDraft, String?>) -> Binding<String> {
        Binding(get: { draft[keyPath: key] ?? "" }, set: { value in
            draft[keyPath: key] = value.isEmpty ? nil : value
            if key == \.model { draft.thinking = nil }
        })
    }

    private var machine: Binding<String> {
        Binding(get: { draft.machineID }, set: { id in
            draft.machineID = id
            let agents = ScheduledTaskTerms.agents(on: id, model: model)
            changeAgent(agents.contains(draft.taskRuntime) ? draft.taskRuntime : agents.first ?? draft.taskRuntime)
        })
    }

    /// The task's project; it runs in the project's current folder on whichever of its
    /// devices runs it. Choosing one keeps the preferred device when it is one of them.
    private var project: Binding<String> {
        Binding(get: { draft.projectID ?? "" }, set: { id in
            draft.projectID = id.isEmpty ? nil : id
            guard let chosen = model.app.workspace.project(id: id) else { return }
            let devices = ScheduledTaskTerms.machines(of: chosen, model: model)
            guard !devices.contains(draft.machineID),
                  let device = devices.first(where: { $0 == chosen.preferredMachineID }) ?? devices.first else { return }
            machine.wrappedValue = device
        })
    }

    private var projectOptions: [String] {
        var ids = [""] + HomePlaces(model: model).projects.map(\.id)
        if let id = draft.projectID, !ids.contains(id) { ids.append(id) }
        return ids
    }

    /// The project's Macs and Linux devices, or every one for a task in no project.
    private var machineOptions: [String] {
        var ids = ScheduledTaskTerms.machines(of: model.app.workspace.project(id: draft.projectID), model: model)
        if !draft.machineID.isEmpty, !ids.contains(draft.machineID) { ids.append(draft.machineID) }
        return ids
    }

    private var agentOptions: [AgentRuntimeKind] {
        var kinds = ScheduledTaskTerms.agents(on: draft.machineID, model: model)
        if !kinds.contains(draft.taskRuntime) { kinds.append(draft.taskRuntime) }
        return kinds
    }

    private func changeAgent(_ runtime: AgentRuntimeKind) {
        draft.runtime = runtime.runtime
        draft.model = nil
        draft.thinking = nil
        draft.permission = nil
        draft.directory = nil
        options = nil
        optionsError = nil
    }

    // MARK: Loading and saving

    private var optionsKey: String {
        [draft.taskRuntime.rawValue, draft.machineID, draft.directory ?? "", draft.model ?? ""].joined(separator: "|")
    }

    private func loadOptions() async {
        let key = optionsKey
        guard !draft.machineID.isEmpty else { return }
        loadingOptions = true
        optionsError = nil
        options = nil
        defer { if !Task.isCancelled, key == optionsKey { loadingOptions = false } }
        do {
            try await Task.sleep(for: .milliseconds(400))
            let value = try await store.taskOptions(for: draft.taskRuntime, machineID: draft.machineID)
            guard !Task.isCancelled, key == optionsKey else { return }
            options = value
        } catch is CancellationError {
        } catch {
            if !Task.isCancelled, key == optionsKey { optionsError = error.localizedDescription }
        }
    }

    private func save() {
        Task {
            if await store.save(draft, entry: editing.entry, detachingFirstOccurrence: scope == .firstOccurrence) { dismiss() }
        }
    }
}
