import AppKit
import SwiftUI
import WovenProtocol

/// Every machine in one list. Machine details open in place; agents' install,
/// sign-in, and update controls live on each agent page.
struct SettingsWorkspacesView: View {
    @Bindable var model: MachinesStore
    let application: ApplicationModel
    var reservesRailControlSpace = false
    var initialMachineID: String?
    var onMoreRuntime: (AgentRuntimeKind, Machine) -> Void
    var onBack: () -> Void
    @State private var selectedMachineID: String?
    @State private var addingMachine = false
    @State private var addingCloud = false
    @State private var setupMachine: Machine?
    @State private var hostName = ""
    @State private var userName = ""
    @State private var acknowledgedMachineAccess = false
    @State private var pendingRemoval: Machine?
    /// The password sheet, while sudo on a machine being removed asks for one.
    @State private var enginePassword: BotsEnginePasswordRequest?
    @State private var logsMachine: Machine?

    private var trimmedHost: String { hostName.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var trimmedUser: String? {
        let user = userName.trimmingCharacters(in: .whitespacesAndNewlines)
        return user.isEmpty ? nil : user
    }

    private var pageTitle: String {
        selectedMachine?.name ?? (addingCloud ? "Add Cloud Workspace" : addingMachine ? "Add Workspace" : "Workspaces")
    }

    private var workspacePage: some View {
        SettingsPage(
            title: pageTitle,
            detail: selectedMachine.map(machineLocation),
            reservesRailControlSpace: reservesRailControlSpace,
            backTitle: selectedMachine != nil || addingMachine || addingCloud ? "Workspaces" : "Settings",
            onBack: {
                if selectedMachineID != nil {
                    selectedMachineID = nil
                } else if addingCloud {
                    addingCloud = false
                } else if addingMachine {
                    addingMachine = false
                } else {
                    onBack()
                }
            }
        ) {
            if let selectedMachine, selectedMachine.isThisMachine {
                localSection(selectedMachine)
                detailsSection(selectedMachine)
            } else if let selectedMachine {
                machineSection(selectedMachine)
                agentsSection(selectedMachine)
                detailsSection(selectedMachine)
                if let error = model.serverErrors[selectedMachine.id] { SettingsError(error) }
            } else if addingCloud {
                SettingsCloudWorkspace(model: model)
            } else if addingMachine {
                machineCard
                if currentPreflight?.ready == true { createCard }
            } else {
                machineList
                if let error = model.listError { SettingsError(error) }
            }
        }
        .id(selectedMachineID)
        .task(id: selectedMachineID) {
            if let selectedMachine {
                model.refreshHarnessesIfStale(on: selectedMachine.id)
                await model.readStorage(on: selectedMachine.id)
            } else {
                model.findMachines()
            }
        }
    }

    private var workspacePresentations: some View {
        workspacePage
        .sheet(item: $logsMachine) { machine in
            VStack(alignment: .leading, spacing: 16) {
                HStack {
                    Text("\(machine.name) logs").font(.settingsSection)
                    Spacer()
                    Button("Refresh") { model.loadLogs(on: machine.id) }
                    Button("Done") { logsMachine = nil }
                }.buttonStyle(SettingsQuietButtonStyle())
                if let error = model.serverErrors[machine.id] { SettingsError(error) }
                ScrollView {
                    Text(model.serverLogs[machine.id] ?? "Loading logs…")
                        .font(.system(size: 11.5, design: .monospaced))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }.scrollIndicators(.never)
            }
            .padding(24).frame(width: 760, height: 520)
            .foregroundStyle(WovenPalette.foreground).background(WovenPalette.background)
        }
        .onChange(of: hostName + userName) { _, _ in
            acknowledgedMachineAccess = false
        }
        .onChange(of: model.machines.map(\.id)) { _, machineIDs in
            if let selectedMachineID, !machineIDs.contains(selectedMachineID) {
                self.selectedMachineID = nil
            }
            if let request = enginePassword, !machineIDs.contains(request.machineID) { enginePassword = nil }
        }
        // Add Cloud Workspace stays open while it is created, then opens it.
        .onChange(of: model.finishedCloudWorkspace) { _, finished in
            guard addingCloud, let machineID = finished else { return }
            model.finishedCloudWorkspace = nil
            addingCloud = false
            selectedMachineID = machineID
        }
        // Add Workspace stays open while the install runs, then opens the new machine.
        .onChange(of: model.finishedInstalls) { _, finished in
            guard addingMachine, let machineID = finished[trimmedHost] else { return }
            model.finishedInstalls[trimmedHost] = nil
            addingMachine = false
            selectedMachineID = machineID
        }
        .onAppear {
            selectedMachineID = selectedMachineID ?? initialMachineID
            presentPendingSetup()
        }
        .debugRequest("add-workspace") { selectedMachineID = nil; addingMachine = true }
        .onChange(of: model.pendingHarnessSetupMachineIDs) { _, _ in presentPendingSetup() }
        .sheet(item: $setupMachine) { machine in
            RemoteHarnessSetupView(application: application, machine: machine) {
                model.dismissHarnessSetup(machine.id)
                setupMachine = nil
            }
        }
    }

    private var workspaceConfirmations: some View {
        workspacePresentations
        .confirmationDialog(
            "Remove \(pendingRemoval?.name ?? "machine")?",
            isPresented: Binding(
                get: { pendingRemoval != nil },
                set: { if !$0 { pendingRemoval = nil } }
            ),
            titleVisibility: .visible
        ) {
            if let pendingRemoval {
                Button("Remove", role: .destructive) {
                    removeMachine(pendingRemoval)
                    self.pendingRemoval = nil
                }
            }
            Button("Cancel", role: .cancel) { pendingRemoval = nil }
        } message: {
            if pendingRemoval?.cloudPlan != nil {
                Text("This deletes the cloud workspace's machine at boat, with its files, then removes it, its chats and its folders from every machine.")
            } else {
                Text("This removes the bots' container engine there, stops and uninstalls the server, then removes the machine, its chats and its folders from every machine.")
            }
        }
        .sheet(item: $enginePassword) { request in
            BotsEnginePasswordSheet(request: request, perform: { password in
                try await model.remove(request.machineID, enginePassword: password)
            }, onClose: { enginePassword = nil })
        }
    }

    /// Asks for the password when sudo there wants one to remove the bots' engine first.
    private func removeMachine(_ machine: Machine) {
        Task {
            do {
                try await model.remove(machine.id)
            } catch let error as ProtocolError where error.code == .passwordNeeded {
                enginePassword = BotsEnginePasswordRequest(machineID: machine.id, machineName: machine.name, action: .remove,
                                                           removingMachine: true)
            } catch {}
        }
    }

    var body: some View {
        workspaceConfirmations
    }

    private func presentPendingSetup() {
        guard setupMachine == nil,
              let machine = model.machines.first(where: { model.pendingHarnessSetupMachineIDs.contains($0.id) }) else { return }
        setupMachine = machine
    }

    private var selectedMachine: Machine? {
        selectedMachineID.flatMap { model.machine(id: $0) }
    }

    private var currentPreflight: MachinePreflight? {
        trimmedHost.isEmpty ? nil : model.machinePreflights[trimmedHost]
    }

    @ViewBuilder private var machineList: some View {
        SettingsSection(title: "This Mac", detail: "Create a blank project or link an existing directory from the sidebar.") {
            if let thisMachine = model.thisMachine {
                SettingsDestinationRow(
                    title: "Local workspace",
                    detail: thisMachine.name,
                    status: localStatus.label,
                    statusTone: localStatus.tone,
                    icon: { MachineConnectionIcon(platform: thisMachine.platform, size: 15) },
                    action: { selectedMachineID = thisMachine.id }
                )
            } else {
                // Until this Mac's server answers, there is no page to open.
                SettingsRow(title: "Local workspace") {
                    SettingsStatus(localStatus.label, tone: localStatus.tone)
                }
            }
        }
        SettingsSection(title: "Remote workspaces", detail: "Agents and files on your other machines.") {
            if model.otherMachines.isEmpty {
                SettingsEmpty("No remote workspaces yet.")
            } else {
                VStack(spacing: 2) {
                    ForEach(model.otherMachines) { machine in machineRow(machine) }
                }
            }
            HStack(spacing: 8) {
                Button("Add workspace") { addingMachine = true }
                Button("Add cloud workspace") { addingCloud = true }
            }
            .buttonStyle(SettingsQuietButtonStyle())
        }
    }

    /// This Mac's server: ready, starting, or not set up yet.
    private var localStatus: (label: String, tone: SettingsStatusTone) {
        let running = model.thisMachine?.isOnline == true
        let starting = model.thisMachine?.connection == .starting
        return (running ? "Ready" : starting ? "Starting" : "Setup required", running ? .good : starting ? .neutral : .warning)
    }

    /// This Mac's page: its status, then how it appears on the other Macs.
    private func localSection(_ machine: Machine) -> some View {
        SettingsSection {
            SettingsRow(title: "Status") {
                SettingsStatus(localStatus.label, tone: localStatus.tone)
            }
            WorkspaceNameRow(settings: application.settings, machine: machine,
                             detail: "How this workspace appears under Remote workspaces on your other Macs.")
        }
    }

    private func statusLabel(_ machine: Machine) -> String {
        if machine.connection != .starting, model.isBusy(machine.id) || model.isMaintainingHarnesses(on: machine.id) {
            return "Working"
        }
        return machine.connection.displayName
    }

    private func statusTone(_ machine: Machine) -> SettingsStatusTone {
        switch machine.connection {
        case .online: .good
        case .starting: .neutral
        case .stopped, .offline: .warning
        }
    }

    private func machineRow(_ machine: Machine) -> some View {
        SettingsDestinationRow(
            title: machine.name,
            detail: machineLocation(machine),
            status: statusLabel(machine),
            statusTone: statusTone(machine),
            icon: { MachineConnectionIcon(platform: machine.platform, size: 15) },
            action: { selectedMachineID = machine.id }
        )
    }

    private func machineSection(_ machine: Machine) -> some View {
        let busy = model.isBusy(machine.id)
        let maintaining = model.isMaintainingHarnesses(on: machine.id)
        return SettingsSection {
            SettingsRow(title: "Status") {
                SettingsStatus(statusLabel(machine), tone: statusTone(machine))
                Menu("Manage") {
                    // A stopped Mac cannot be reached to start it.
                    if machine.platform == .linux {
                        Button("Start") { manage(machine.id) { try await model.startServer(on: machine.id) } }
                            .disabled(machine.isOnline || maintaining)
                    }
                    Button("Stop") { manage(machine.id) { _ = try await model.stopServer(on: machine.id, confirmed: true) } }
                        .disabled(!machine.isOnline || maintaining)
                    Button("Restart") { manage(machine.id) { _ = try await model.restartServer(on: machine.id, confirmed: true) } }
                        .disabled(!machine.isOnline || maintaining)
                    Divider()
                    if machine.platform == .linux {
                        Button("Update server") { model.updateServer(on: machine.id) }
                            .disabled(maintaining)
                    }
                    Button("Logs") { model.loadLogs(on: machine.id); logsMachine = machine }
                        .disabled(machine.platform == .mac && !machine.isOnline)
                    Divider()
                    Button("Remove…", role: .destructive) { pendingRemoval = machine }
                        .disabled(maintaining)
                }
                .menuStyle(.button)
                .fixedSize()
                .buttonStyle(SettingsQuietButtonStyle())
                .disabled(busy)
            }
            WorkspaceNameRow(settings: application.settings, machine: machine,
                             detail: "How this workspace appears under Remote workspaces in the sidebar.")
            if maintaining {
                SettingsNote("Harnesses are installing or updating. Stopping, updating or removing this workspace waits until they finish.")
            }
        }
    }

    /// A machine's action; its error shows on that machine's page until its next action.
    private func manage(_ machineID: String, _ action: @escaping () async throws -> Void) {
        model.serverErrors[machineID] = nil
        Task {
            do {
                try await action()
            } catch {
                model.serverErrors[machineID] = error.localizedDescription
            }
        }
    }

    /// Shown once the machine's own server has reported its disk.
    @ViewBuilder private func detailsSection(_ machine: Machine) -> some View {
        if let storage = model.machineStorage[machine.id] {
            SettingsSection(title: "Details") {
                SettingsValueRow(label: "Storage", value: storageCapacityLabel(
                    capacity: storage.capacityBytes, available: storage.availableBytes))
            }
        }
    }

    private func machineLocation(_ machine: Machine) -> String {
        if let plan = machine.cloudPlan { return "Cloud · \(plan.name)" }
        return model.address(of: machine.id) ?? machine.platform.displayName
    }

    private var machineCard: some View {
        SettingsSection(title: "Machine", detail: "Choose a machine, then check that it can run a workspace. Remote workspaces run Woven Matter directly on Linux.") {
            SettingsField("Tailnet machines") {
                VStack(alignment: .leading, spacing: 8) {
                    let onlineMachines = model.tailnetMachines
                    if onlineMachines.isEmpty, !model.isFindingMachines {
                        Text("No online machines discovered")
                            .font(.settingsSecondary)
                            .foregroundStyle(WovenPalette.mutedForeground)
                    }
                    ForEach(onlineMachines) { machine in
                        Button {
                            hostName = machine.hostName
                            inspectMachine()
                        } label: {
                            HStack(spacing: 8) {
                                Text(machine.name)
                                if trimmedHost == machine.hostName {
                                    Text("Selected").font(.settingsSecondary.weight(.medium))
                                }
                            }
                        }
                        .buttonStyle(SettingsQuietButtonStyle())
                    }
                    Button(model.isFindingMachines ? "Discovering…" : "Refresh") {
                        model.findMachines()
                    }
                    .buttonStyle(SettingsQuietButtonStyle())
                    .disabled(model.isFindingMachines)
                }
            }

            SettingsField("Tailscale machine") {
                TextField("machine.tailnet-name.ts.net", text: $hostName)
                    .wovenInput()
                    .onSubmit { inspectMachine() }
            }
            SettingsField("Remote username (optional)") {
                TextField("Resolved by SSH config", text: $userName)
                    .wovenInput()
            }
            SettingsNote("Requires connected Tailscale on both machines. Uses your SSH agent; Woven Matter does not store SSH keys.")
            let inspecting = model.inspectingHostnames.contains(trimmedHost)
            Button(inspecting ? "Inspecting machine…" : "Inspect machine") { inspectMachine() }
                .buttonStyle(SettingsQuietButtonStyle())
                .disabled(inspecting || trimmedHost.isEmpty)
            if currentPreflight == nil, !inspecting {
                Text(trimmedHost.isEmpty
                    ? "Select a machine to see whether it is ready."
                    : "Inspect this machine to continue. Inspection makes no changes.")
                    .font(.settingsSecondary)
                    .foregroundStyle(WovenPalette.mutedForeground)
            }
            if let error = model.machineErrors[trimmedHost] { SettingsError(error) }
            if let preflight = currentPreflight {
                SettingsInset {
                    VStack(alignment: .leading, spacing: 8) {
                        SettingsValueRow(label: "Selected machine", value: trimmedHost)
                        SettingsValueRow(
                            label: "Machine status",
                            value: preflight.ready ? "Ready to create a workspace" : "Needs attention"
                        )
                        SettingsValueRow(
                            label: "Runtime",
                            value: "Native Linux service · \(preflight.architecture)"
                        )
                        SettingsValueRow(label: "Machine storage", value: storageCapacityLabel(
                            capacity: preflight.storageCapacityBytes, available: preflight.storageAvailableBytes))
                        if !preflight.limitations.isEmpty {
                            Text(preflight.limitations.joined(separator: " "))
                                .font(.settingsSecondary)
                                .foregroundStyle(WovenPalette.mutedForeground)
                        }
                    }
                }
            }
        }
        .disabled(installing)
    }

    private var installing: Bool { model.installingHostnames.contains(trimmedHost) }

    private func inspectMachine() {
        guard !trimmedHost.isEmpty else { return }
        model.inspectMachine(hostName: trimmedHost, userName: trimmedUser)
    }

    private var createCard: some View {
        SettingsSection(title: "Create workspace", detail: "On \(trimmedHost)") {
            SettingsNote("Files use available disk space on the remote machine.")
            SettingsNote(hostWarning(user: trimmedUser, host: hostName))
            Toggle("I understand this workspace's access to the machine", isOn: $acknowledgedMachineAccess)

            Button(installing ? "Creating…" : "Create workspace") {
                model.installServer(hostName: trimmedHost, userName: trimmedUser)
            }
            .buttonStyle(WovenPrimaryButtonStyle())
            .disabled(installing || currentPreflight?.ready != true || !acknowledgedMachineAccess)
            if installing { WorkspaceInstallProgress(stage: model.installStages[trimmedHost], target: trimmedHost) }
        }
    }

    private func hostWarning(user: String?, host: String) -> String {
        "This workspace runs agents as \(user ?? "the SSH user")@\(host) with that user's full permissions. There is no container isolation."
    }

    private func agentsSection(_ machine: Machine) -> some View {
        SettingsSection(title: "Agents") {
            let harnesses = model.harnesses(on: machine.id)
            if harnesses.isEmpty {
                // Until its first read returns, a machine that is up or coming up is being checked.
                if machine.connection == .starting || (machine.isOnline && !model.runtimesRead.contains(machine.id)
                    && !model.harnessInventoryUnavailable.contains(machine.id)) {
                    SettingsEmpty("Checking…")
                } else {
                    SettingsEmpty("Start the workspace or refresh to check for agents.")
                }
            } else {
                VStack(spacing: 2) {
                    ForEach(harnesses) { harness in
                        SettingsDestinationRow(
                            title: harness.runtimeKind.displayName,
                            detail: harness.runtimeKind == .defaultAgent
                                ? HarnessAccountPresentation.providerSummary(model.providerSignIns(on: machine.id))
                                : HarnessAccountPresentation.accountLabel(harness.runtimeKind,
                                    status: model.signInStatus(harness.runtimeKind, on: machine.id)),
                            status: harness.state.displayName,
                            statusTone: harness.state == .ready ? .good : harness.state == .settingUp ? .neutral : .warning,
                            icon: { HarnessLogoIcon(logo: HarnessLogo(runtimeKind: harness.runtimeKind), size: 15) },
                            action: { onMoreRuntime(harness.runtimeKind, machine) }
                        )
                    }
                }
            }
            Button("Set up harnesses") { setupMachine = machine }
                .buttonStyle(SettingsQuietButtonStyle())
            if model.harnessInventoryUnavailable.contains(machine.id), machine.connection != .starting {
                SettingsNote("Runtime inventory unavailable. Open an agent and check for updates to retry.")
            }
        }
    }

    private func storageCapacityLabel(capacity: Int64?, available: Int64?) -> String {
        guard let capacity, let available else { return "Unavailable" }
        let free = ByteCountFormatter.string(fromByteCount: max(available, 0), countStyle: .file)
        let total = ByteCountFormatter.string(fromByteCount: max(capacity, 0), countStyle: .file)
        return "\(free) available of \(total)"
    }
}

/// What a workspace is called under Remote workspaces in every Mac's sidebar. The machine
/// keeps its own name; an empty field goes back to it.
private struct WorkspaceNameRow: View {
    let settings: SettingsStore
    let machine: Machine
    let detail: String
    /// The field's text while it differs from what is saved.
    @State private var draft: String?
    @State private var saving = false
    @State private var error: String?

    private var saved: String { settings.workspaceName(of: machine.id) ?? "" }
    private var text: String { draft ?? saved }
    private var changed: Bool { stored(text) != saved }

    /// What saving `text` stores: nothing for an empty field or the machine's own name.
    private func stored(_ text: String) -> String {
        let name = String(text.trimmingCharacters(in: .whitespacesAndNewlines).prefix(SettingsStore.maximumWorkspaceNameLength))
        return name == machine.name ? "" : name
    }

    var body: some View {
        SettingsRow(title: "Appears as", detail: error ?? detail) {
            TextField(text: Binding(get: { text }, set: { draft = $0 }),
                      prompt: Text(verbatim: machine.name)) { Text("Appears as") }
                .labelsHidden()
                .wovenInput()
                .frame(width: 220)
                .disabled(saving)
                .onSubmit { save() }
            Button("Save") { save() }
                .buttonStyle(SettingsQuietButtonStyle())
                .disabled(!changed || saving)
        }
        // Whatever is saved, here or on another Mac, replaces the field, so Save never undoes
        // a name unseen. The field is locked while its own save is under way.
        .onChange(of: saved) { _, _ in
            draft = nil
            error = nil
        }
    }

    private func save() {
        guard changed, !saving else { return }
        let name = stored(text)
        saving = true
        Task {
            do {
                try await settings.setWorkspaceName(name, for: machine)
                draft = nil
                error = nil
            } catch {
                self.error = "Couldn't save the name. \(error.localizedDescription)"
            }
            saving = false
        }
    }
}

/// Where creating a workspace has got to: a bar at the current stage's place
/// among them all, and its name. A cloud workspace's machine is made at boat first.
struct WorkspaceInstallProgress: View {
    let stage: InstallStage?
    /// Where the release is sent, for "Sending to …".
    let target: String
    var cloud = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let stages = InstallStage.allCases.filter { cloud || $0 != .provisioning }
        let current = stage ?? stages[0]
        let index = stages.firstIndex(of: current) ?? 0
        VStack(alignment: .leading, spacing: 6) {
            ProgressView(value: (Double(index) + 0.5) / Double(stages.count))
                .progressViewStyle(.linear)
                .tint(WovenPalette.primary)
                .animation(reduceMotion ? nil : .easeOut(duration: 0.35), value: index)
            SettingsNote(label(current))
        }
        .frame(maxWidth: 320, alignment: .leading)
        .accessibilityElement(children: .combine)
    }

    private func label(_ stage: InstallStage) -> String {
        switch stage {
        case .provisioning: "Starting the machine at boat…"
        case .checking: "Checking the machine…"
        case .packing: "Packing Woven Matter…"
        case .sending: "Sending to \(target)…"
        case .node: "Installing Node…"
        case .starting: "Starting the server…"
        case .connecting: "Connecting…"
        }
    }
}
