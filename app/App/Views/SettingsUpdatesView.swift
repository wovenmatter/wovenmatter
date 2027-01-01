import SwiftUI

/// Settings → Updates: this Mac's version with Check for updates and Update this Mac, three
/// rows that update all your machines at once, then each machine, which opens to update
/// everything on it or one part: Woven Matter or a harness. Updates
/// run side by side; only the rows an update covers wait.
struct SettingsUpdatesView: View {
    @Bindable var model: ApplicationModel
    var reservesRailControlSpace = false
    var backTitle = "Settings"
    let onBack: () -> Void

    private var updates: UpdatesStore { model.updates }
    private var thisMac: Machine? { model.machines.thisMachine }
    private var thisMacState: UpdatesStore.MachineState { thisMac.map { updates.state(of: $0.id) } ?? .init() }

    var body: some View {
        SettingsPage(
            title: "Updates",
            detail: "Woven Matter and its harnesses on this Mac and your other machines.",
            reservesRailControlSpace: reservesRailControlSpace,
            backTitle: backTitle,
            onBack: onBack
        ) {
            overview
            allMachines
            yourMachines
        }
        .task {
            updates.checkRelease()
            await model.channels.refresh()
        }
    }

    private func start(_ request: UpdatesStore.Request) {
        updates.start(request)
    }

    // MARK: This Mac, then all your machines

    /// "Woven Matter 0.4.3".
    private var thisMacProduct: String {
        "Woven Matter \(thisMac?.appVersion ?? "")".trimmingCharacters(in: .whitespaces)
    }

    private static let thisMacAbout = "This updates the Woven Matter desktop app on this Mac."

    private var thisMacIsBehind: Bool { thisMacState.appUpdateAvailable }

    @ViewBuilder private func status(_ check: UpdateCheck) -> some View {
        switch check {
        case .notChecked: SettingsStatus("Not checked")
        case .checking: SettingsStatus("Checking")
        case .unavailable: SettingsStatus("Couldn’t check", tone: .warning)
        case .available: SettingsStatus("Update available", tone: .warning)
        case .manual: SettingsStatus("Update by hand", tone: .warning)
        case .current: SettingsStatus("Up to date", tone: .good)
        }
    }

    /// This Mac's version, Check for updates and, when a release is newer, the page's one
    /// primary button: Update this Mac (only its Woven Matter app).
    private var overview: some View {
        SettingsSection {
            SettingsRow(title: "This Mac · " + thisMacProduct, detail: Self.thisMacAbout) {
                if updates.checking { ProgressView().controlSize(.small) }
                else if thisMacState.updatingApp { ProgressView().controlSize(.small) }
                else if thisMacIsBehind, let latest = updates.latestVersion {
                    SettingsStatus("\(latest) available", tone: .warning)
                } else { status(thisMacState.appCheck) }
                Button(updates.checking ? "Checking…" : "Check for updates") { updates.checkAll() }
                    .buttonStyle(SettingsQuietButtonStyle())
                    .disabled(updates.checking)
                if thisMacIsBehind, let thisMac {
                    Button("Update this Mac") { updates.start(.app(machineID: thisMac.id)) }
                        .buttonStyle(WovenPrimaryButtonStyle())
                        .disabled(!updates.canStart(.app(machineID: thisMac.id)))
                }
            }
            if updates.releaseError != nil {
                SettingsNote("The newest release couldn't be checked. Woven Matter is using the last known versions.")
            }
            ForEach(updates.failures, id: \.self) { SettingsError($0) }
        }
    }

    /// One kind of thing on every machine at once.
    private var allMachines: some View {
        let states = updates.machines
        let machines = model.machines.onlineMachines
        let apps = UpdateCheck.summary(machines.map { states[$0.id]?.appCheck ?? .notChecked })
        let harnesses = UpdateCheck.summary(machines.map { states[$0.id]?.harnessCheck ?? .notChecked })
        return SettingsSection {
            updateRow("Update everything", detail: "Update everything across your online machines.",
                      request: .everything, check: .summary([apps, harnesses]))
            updateRow("Update just Woven Matter", detail: "Update just the Woven Matter apps across your online machines.",
                      request: .apps, check: apps)
            updateRow("Update just the harnesses", detail: "Update just the harnesses across your online machines.",
                      request: .harnesses, check: harnesses)
        }
    }

    /// Only enable a bulk Update once its checks have finished.
    private func updateRow(_ title: String, detail: String, request: UpdatesStore.Request, check: UpdateCheck,
                           accessibility: String? = nil) -> some View {
        let canStart = updates.canStart(request)
        let updating = updates.isUpdating(request)
        return SettingsRow(title: title, detail: detail) {
            if updating {
                ProgressView().controlSize(.small)
            } else if check != .available { status(check) }
            Button(updating ? "Updating…" : "Update") { start(request) }
                .buttonStyle(SettingsQuietButtonStyle())
                .disabled(check != .available || !canStart)
                .accessibilityLabel(accessibility ?? title)
        }
    }

    // MARK: Your machines

    /// This Mac, then other Macs, then Linux machines.
    private var machineList: [Machine] {
        let others = model.machines.otherMachines.sorted { ($0.platform == .linux ? 1 : 0) < ($1.platform == .linux ? 1 : 0) }
        return (thisMac.map { [$0] } ?? []) + others
    }

    private var yourMachines: some View {
        SettingsSection(title: "Your machines") {
            ForEach(machineList) { machine in
                machineRow(machine)
                    .task(id: machine.isOnline) {
                        if machine.isOnline { await model.machines.checkHarnessesIfStale(on: machine.id) }
                    }
            }
        }
    }

    private func hasChannels(_ machine: Machine) -> Bool { model.channels.channelMachines.contains(machine.id) }

    /// "Woven Matter 0.4.3 · Channels", the version it's on and whether channels run there.
    private func machineSummary(_ machine: Machine) -> String {
        let product = machine.isThisMachine ? thisMacProduct
            : (machine.platform == .linux ? "Woven server" : "Woven Matter") + (machine.appVersion.map { " " + $0 } ?? "")
        return [product, hasChannels(machine) ? "Channels" : nil].compactMap { $0 }.joined(separator: " · ")
    }

    /// A machine's name and version. Opening it shows its Update buttons.
    private func machineRow(_ machine: Machine) -> some View {
        let state = updates.state(of: machine.id)
        let offline = !machine.isOnline
        return SettingsDisclosureRow(machine.name, detail: machineSummary(machine)) {
            if state.isUpdating {
                ProgressView().controlSize(.small)
                SettingsStatus("Updating", tone: .neutral)
            } else if offline {
                SettingsStatus(machine.connection.displayName, tone: .neutral)
            } else if !machine.syncs {
                SettingsStatus("Can't sync right now", tone: .warning)
            } else { status(state.check) }
        } content: {
            if !offline && !machine.syncs {
                SettingsNote("It runs another release, with a different library. Update the machine that's behind and they sync again.")
            }
            updateRow("Update everything on this machine", detail: everythingDetail(machine),
                      request: .machine(machine.id), check: offline ? .notChecked : state.check,
                      accessibility: "Update everything on \(machine.name)")
            appRow(machine, state)
            harnessRows(machine, state)
        }
    }

    private func everythingDetail(_ machine: Machine) -> String {
        let product = machine.platform == .linux ? "the Woven server" : "Woven Matter"
        return "Updates \(product) and every harness on this machine."
    }

    /// One machine's Woven Matter, or a Linux machine's Woven server, alone.
    private func appRow(_ machine: Machine, _ state: UpdatesStore.MachineState) -> some View {
        let outdated = state.appUpdateAvailable
        let request = UpdatesStore.Request.app(machineID: machine.id)
        let detail = machine.isThisMachine ? Self.thisMacAbout
            : machine.platform == .mac ? "This updates Woven Matter on that Mac. It installs and relaunches there, with nothing to click."
            : outdated && state.appWaitsForThisMac ? "Update this Mac first. Its Woven Matter brings this server's update."
            : "This updates the Woven server on this machine."
        return SettingsRow(title: "Update just Woven Matter", detail: detail) {
            if state.updatingApp { ProgressView().controlSize(.small) }
            else if !machine.isOnline { SettingsStatus(machine.connection.displayName, tone: .neutral) }
            else { status(state.appCheck) }
            Button(state.updatingApp ? "Updating…" : "Update") { start(request) }
                .buttonStyle(SettingsQuietButtonStyle())
                .disabled(!machine.isOnline || !outdated || state.appWaitsForThisMac || !updates.canStart(request))
                .accessibilityLabel("Update just Woven Matter on \(machine.isThisMachine ? "this Mac" : machine.name)")
        }
    }

    // MARK: Harnesses

    /// Each harness on a machine, with its versions and its own Update.
    @ViewBuilder private func harnessRows(_ machine: Machine, _ state: UpdatesStore.MachineState) -> some View {
        if let harnesses = state.harnesses {
            if harnesses.isEmpty { SettingsNote("No harnesses are installed here yet.") }
            ForEach(harnesses) { harness($0, on: machine) }
        } else if let error = state.harnessError {
            SettingsRow(title: "Harnesses", detail: error) { SettingsStatus("Unavailable", tone: .warning) }
        } else if machine.isOnline {
            SettingsRow(title: "Harnesses") {
                ProgressView().controlSize(.small)
                SettingsStatus("Checking", tone: .neutral)
            }
        }
    }

    private func harness(_ harness: UpdatesStore.Harness, on machine: Machine) -> some View {
        let request = UpdatesStore.Request.harness(machineID: machine.id, harnessID: harness.id)
        let active = harness.updating || updates.isUpdating(request)
        return VStack(alignment: .leading, spacing: 4) {
            SettingsRow(title: harness.name, detail: harness.versions) {
                if active || harness.check == .checking { ProgressView().controlSize(.small) }
                if active { SettingsStatus("Updating") }
                else if !machine.isOnline { SettingsStatus(machine.connection.displayName) }
                else { status(harness.check) }
                if machine.isOnline && harness.check == .available {
                    Button("Update") { updates.start(request) }
                        .buttonStyle(SettingsQuietButtonStyle())
                        .disabled(active || !updates.canStart(request))
                        .accessibilityLabel("Update \(harness.name) on \(machine.isThisMachine ? "this Mac" : machine.name)")
                }
            }
            if let note = harness.note { SettingsNote(note) }
            if let error = harness.error { SettingsError(error) }
        }
    }
}

/// Elsewhere in Settings, a machine that can't sync is one line that opens Settings → Updates.
struct UpdatesStatusLink: View {
    @Bindable var updates: UpdatesStore
    let onOpen: () -> Void

    var body: some View {
        if updates.cannotSync || updates.updatingSoftware {
            SettingsSection {
                SettingsSummaryLink(
                    title: "Can't sync right now",
                    value: updates.updatingSoftware ? "Updating…" : "Open Updates",
                    tone: .warning,
                    action: onOpen
                )
            }
        }
    }
}
