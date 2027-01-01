import AppKit
import SwiftUI

/// One harness's account, then its software and diagnostics, on each machine in scope.
/// This is the only place these controls live; machine pages show status and link here.
struct SettingsHarnessAccounts: View {
    @Bindable var model: ApplicationModel
    let runtimeKind: AgentRuntimeKind
    let scope: String

    private var machines: MachinesStore { model.machines }
    private var inScope: [Machine] { machines.machines(inScope: scope) }
    private var others: [Machine] { inScope.filter { !$0.isThisMachine } }
    private var thisMachine: Machine? { inScope.first(where: \.isThisMachine) }

    var body: some View {
        SettingsSection(title: "\(runtimeKind.displayName) account") {
            if thisMachine != nil {
                localLabel
                SettingsHarnessSignInControl(model: model, runtimeKind: runtimeKind)
            }
            ForEach(others) { machine in
                perMachine(machine) {
                    SettingsRemoteHarnessAccountView(model: machines,
                        runtimeKind: runtimeKind, machine: machine, embedded: true)
                }
                .task { machines.refreshHarnessesIfStale(on: machine.id) }
            }
            if scope != "global", inScope.isEmpty {
                SettingsEmpty("This device is no longer configured.")
            }
            if let subscription = runtimeKind.subscriptionName, !inScope.isEmpty {
                SettingsNote("On each device, this sign-in is also the \(subscription) subscription Pi Durable and channels use there, in Subscriptions & API Keys.")
            }
        }
        if !inScope.isEmpty {
            SettingsSection(title: "Software") {
                if let thisMachine {
                    localLabel
                    SettingsRemoteHarnessSoftware(model: machines, runtimeKind: runtimeKind, machine: thisMachine)
                        .task { machines.refreshHarnessesIfStale(on: thisMachine.id) }
                }
                ForEach(others) { machine in
                    perMachine(machine) {
                        SettingsRemoteHarnessSoftware(model: machines, runtimeKind: runtimeKind, machine: machine)
                    }
                }
            }
        }
    }

    /// With other machines listed too, this Mac's part gets a label.
    @ViewBuilder private var localLabel: some View {
        if scope == "global" && !others.isEmpty {
            Text("This Mac")
                .font(.settingsBody)
                .foregroundStyle(WovenPalette.mutedForeground)
        }
    }

    /// Each other machine folds into a row when several are listed.
    @ViewBuilder private func perMachine<Content: View>(
        _ machine: Machine, @ViewBuilder content: () -> Content
    ) -> some View {
        if scope == "global" {
            SettingsSummaryRow(machine.name) { content() }
        } else {
            content()
        }
    }

}

/// A harness's installed components on one machine, with install, update and diagnostics.
struct SettingsRemoteHarnessSoftware: View {
    @Bindable var model: MachinesStore
    let runtimeKind: AgentRuntimeKind
    let machine: Machine

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            let harness = model.harness(runtimeKind, on: machine.id)
            let installing = model.operation(runtimeKind, on: machine.id) == .install
            let busy = model.isMaintaining(runtimeKind, on: machine.id) || model.isCheckingHarness(runtimeKind, on: machine.id)
            let unavailable = model.harnessInventoryUnavailable.contains(machine.id)
            if harness != nil || !unavailable {
                SettingsRuntimeSummaryRow(
                    summary: harness?.state == .unavailable ? runtimeKind.displayName : harness?.summary ?? "Checking installed components…",
                    status: harness.map { $0.incompatible != nil ? "Incompatible" : $0.isInstalled ? "Installed" : $0.state.displayName }
                        ?? "Checking",
                    tone: harness?.incompatible != nil ? .warning : harness?.isInstalled == true ? .good : harness == nil || harness?.state == .settingUp ? .neutral : .warning
                ) {
                    if harness?.needsAdapter == true {
                        // The CLI is here; its adapter comes with Woven Matter.
                        EmptyView()
                    } else if let harness, !harness.isInstalled, harness.needsWovenUpdate {
                        // The note below says to update Woven Matter there first.
                        EmptyView()
                    } else if let harness, !harness.isInstalled, harness.state != .unavailable {
                        Button(installing ? "Installing…" : (harness.failureCount > 0 ? "Retry install" : "Install")) {
                            model.install(runtimeKind, on: machine.id)
                        }
                        .buttonStyle(SettingsQuietButtonStyle())
                        .disabled(busy)
                        .accessibilityLabel("Install " + runtimeKind.displayName)
                    } else {
                        SettingsHarnessUpdateButton(model: model, runtimeKind: runtimeKind, machineID: machine.id)
                    }
                }
                if let harness {
                    ForEach(harness.ownership, id: \.self) { SettingsNote($0) }
                    if let others = harness.otherInstallations { SettingsNote(others) }
                    if let incompatible = harness.incompatible { SettingsError(incompatible) }
                    if harness.versionCheck == .unavailable {
                        SettingsNote("Couldn’t check for updates.")
                    }
                    if let manual = harness.manualUpdate { SettingsNote(manual) }
                    if harness.failureCount >= 2, let diagnostic = harness.diagnostic {
                        Button("Copy diagnostic") {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(diagnostic, forType: .string)
                        }.buttonStyle(SettingsQuietButtonStyle())
                    }
                }
                if let error = model.harnessError(runtimeKind, on: machine.id) { SettingsError(error) }
            } else { SettingsEmpty("Connect this device to manage software.") }
        }
    }
}

/// Check for updates, or update when one is available, for a harness on one machine.
struct SettingsHarnessUpdateButton: View {
    @Bindable var model: MachinesStore
    let runtimeKind: AgentRuntimeKind
    let machineID: String

    var body: some View {
        let harness = model.harness(runtimeKind, on: machineID)
        let checking = model.isCheckingHarness(runtimeKind, on: machineID)
        let updating = model.operation(runtimeKind, on: machineID) == .update
        let failedUpdate = harness.map { $0.failureCount > 0 && $0.isInstalled } == true
        let hasUpdate = harness?.isInstalled == true && harness?.needsWovenUpdate == false && harness?.installation?.canUpdate == true
            && (harness?.updateAvailable == true || failedUpdate)
        let retryCheck = harness?.versionCheck == .unavailable
        let label = checking ? "Checking…" : updating ? "Updating…"
            : hasUpdate ? (failedUpdate ? "Retry update" : "Update")
            : retryCheck ? "Retry check" : "Check for updates"
        Button(label) {
            if hasUpdate { model.update(runtimeKind, on: machineID) }
            else { model.checkForUpdates(runtimeKind, on: machineID) }
        }
        .buttonStyle(SettingsQuietButtonStyle())
        .disabled(checking || model.isMaintaining(runtimeKind, on: machineID))
        .accessibilityLabel(label + " for " + runtimeKind.displayName)
    }
}

