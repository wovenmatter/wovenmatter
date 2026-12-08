import SwiftUI
import WovenProtocol

struct ScheduledTaskFields: View {
    @Bindable var model: ApplicationModel
    @Binding var draft: ScheduleDraft
    @State private var metadata: SessionSettings?
    @State private var loading = false
    @State private var refreshID = 0
    @State private var error: String?

    static func machineName(_ id: String, in model: ApplicationModel) -> String {
        guard !id.isEmpty else { return "This Mac" }
        return model.machines.machine(id: id)?.name ?? "Unavailable device"
    }

    private var catalogKey: String {
        [draft.taskRuntime.rawValue, draft.machineID, draft.directory ?? "", draft.model ?? ""].joined(separator: "|")
    }
    private func choice(_ key: WritableKeyPath<ScheduleDraft, String?>) -> Binding<String> {
        Binding(get: { draft[keyPath: key] ?? "" }, set: { value in
            draft[keyPath: key] = value.isEmpty ? nil : value
            if key == \.model { draft.thinking = nil }
        })
    }
    private var machine: Binding<String> {
        Binding(get: { draft.machineID.isEmpty ? model.thisMachineID ?? "" : draft.machineID }, set: { id in
            draft.machineID = id
            changeAgent(draft.taskRuntime)
        })
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            Text("Session").font(.system(size: 14, weight: .semibold))
            FormField("Workspace") {
                FormMenuPicker(title: "Workspace", selection: workspace, options: workspaceOptions, label: workspaceName)
            }
            FormField("Preferred device") {
                FormMenuPicker(title: "Preferred device", selection: machine, options: machineOptions) { id in
                    Self.machineName(id, in: model)
                }
            }
            FormField("Agent") {
                FormMenuPicker(title: "Agent", selection: Binding(get: { draft.taskRuntime }, set: {
                    changeAgent($0)
                }), options: AgentRuntimeKind.presentationOrder, label: { $0.displayName })
            }
            FormField("Working directory") {
                TextField("Working directory", text: choice(\.directory))
                    .modifier(FormInputStyle())
            }
            HStack {
                Text("Session settings").font(.system(size: 12, weight: .medium))
                Spacer()
                if loading { ProgressView().controlSize(.small) }
                Button("Refresh") { refreshID += 1 }.buttonStyle(WovenQuietButtonStyle()).disabled(loading)
            }
            optionPicker("Model", selection: choice(\.model), choices: metadata?.selectableModels ?? [], metadata: metadata?.modelOptionMetadata ?? [:])
            optionPicker("Thinking level", selection: choice(\.thinking), choices: metadata?.selectableThinkingLevels ?? [], metadata: metadata?.thinkingOptionMetadata ?? [:])
            optionPicker("Access", selection: choice(\.permission), choices: metadata?.permissionOptions ?? [], metadata: metadata?.permissionOptionMetadata ?? [:])
            if let error { Text(error).font(.system(size: 11.5)).foregroundStyle(WovenPalette.danger).fixedSize(horizontal: false, vertical: true) }
            if draft.recurrence != nil {
                FormField("Send each occurrence to") {
                    FormMenuPicker(title: "Send each occurrence to", selection: $draft.newSessionEachRun,
                        options: [false, true], label: ScheduleDraft.taskSessionModeLabel)
                }
            }
            FormField("Prompt") {
                TextEditor(text: $draft.prompt)
                    .scrollContentBackground(.hidden).scrollIndicators(.never)
                    .frame(height: 120)
                    .modifier(FormInputStyle())
                    .accessibilityLabel("Scheduled task prompt")
            }
        }
        .font(.system(size: 12.5))
        .task(id: catalogKey + "|" + String(refreshID)) { await loadMetadata() }
    }

    private func workspaceName(_ id: String) -> String {
        guard !id.isEmpty else { return "All workspaces" }
        return model.workspace.workspace(id: id)?.name ?? "Unavailable workspace"
    }

    /// The task's workspace; it runs in the workspace's current folder on whichever of its
    /// devices runs it. Choosing one keeps the preferred device when it is one of them.
    private var workspace: Binding<String> {
        Binding(get: { draft.workspaceID ?? "" }, set: { id in
            draft.workspaceID = id.isEmpty ? nil : id
            guard let chosen = model.workspace.workspace(id: id), !chosen.machineIDs.contains(machine.wrappedValue),
                  let device = chosen.preferredMachineID ?? chosen.machineIDs.first else { return }
            machine.wrappedValue = device
        })
    }

    /// The workspace's devices, or every device for a task in no workspace.
    private var machineOptions: [String] {
        var options = model.workspace.workspace(id: draft.workspaceID ?? "")?.machineIDs ?? model.machines.machines.map(\.id)
        if !options.contains(machine.wrappedValue) { options.append(machine.wrappedValue) }
        return options
    }

    private var workspaceOptions: [String] {
        var options = [""] + model.workspaces.map(\.id)
        if !options.contains(workspace.wrappedValue) { options.append(workspace.wrappedValue) }
        return options
    }

    private func optionPicker(_ title: String, selection: Binding<String>, choices: [String], metadata: [String: SessionOptionMetadata]) -> some View {
        let options = [""] + choices + (selection.wrappedValue.isEmpty || choices.contains(selection.wrappedValue) ? [] : [selection.wrappedValue])
        return FormField(title) {
            FormMenuPicker(title: title, selection: selection, options: options) {
                $0.isEmpty ? "Agent default" : metadata[$0]?.name ?? $0
            }
        }.disabled(loading)
    }

    private func changeAgent(_ runtime: AgentRuntimeKind) {
        draft.runtime = runtime.runtime
        draft.model = nil
        draft.thinking = nil
        draft.permission = nil
        draft.directory = nil
        metadata = nil
        error = nil
    }

    private func loadMetadata() async {
        let key = catalogKey
        loading = true; error = nil; metadata = nil
        defer { if !Task.isCancelled, key == catalogKey { loading = false } }
        do {
            try await Task.sleep(for: .milliseconds(400))
            let value = try await model.scheduledTasks.taskOptions(for: draft.taskRuntime, machineID: draft.machineID.isEmpty ? nil : draft.machineID)
            guard !Task.isCancelled, key == catalogKey else { return }
            metadata = value
        } catch is CancellationError { }
        catch { if !Task.isCancelled, key == catalogKey { self.error = error.localizedDescription } }
    }
}
