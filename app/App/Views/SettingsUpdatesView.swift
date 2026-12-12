import SwiftUI

/// Settings → Updates: this Mac's version with Check for updates and Update this Mac, three
/// rows that update all your machines at once, then each machine, which opens to update
/// everything on it or one part: Woven Matter, the bots where they run, or a harness. A batch finishes harnesses and remote work
/// before allowing the local installer to relaunch the app.
struct SettingsUpdatesView: View {
    @Bindable var model: ApplicationModel
    var reservesRailControlSpace = false
    var backTitle = "Settings"
    let onBack: () -> Void

    private var updates: UpdatesStore { model.updates }
    private var bots: BotsStore { model.bots }
    /// An update that would stop the bots' work or move them to a new image, waiting for the alert.
    @State private var confirming: UpdatesStore.Request?
    @State private var confirmingInterruption = false
    private var thisMac: Machine? { model.machines.thisMachine }
    private var thisMacState: UpdatesStore.MachineState { thisMac.map { updates.state(of: $0.id) } ?? .init() }

    var body: some View {
        SettingsPage(
            title: "Updates",
            detail: "Woven Matter, its harnesses and your bots on this Mac and your other machines.",
            reservesRailControlSpace: reservesRailControlSpace,
            backTitle: backTitle,
            onBack: onBack
        ) {
            overview
            allMachines
            yourMachines
        }
        .task {
            updates.loadIfNeeded()
            await model.bots.refresh()
        }
        .alert(alertTitle, isPresented: Binding(get: { confirming != nil }, set: { if !$0 { confirming = nil } }),
               presenting: confirming) { request in
            Button("Update") {
                confirming = nil
                updates.start(request)
            }
            Button("Cancel", role: .cancel) { confirming = nil }
        } message: { request in
            if case .bots = request { Text(botsUpdateWarning) }
            else { Text("This also updates your bots. " + botsUpdateWarning) }
        }
    }

    /// The alert names what its Update starts.
    private var alertTitle: String {
        switch confirming {
        case .bots?: "Update your bots?"
        case .machine?: "Update everything on this machine?"
        default: "Update everything?"
        }
    }

    /// Starts an update, after the alert when it would stop the bots' work or move them.
    private func start(_ request: UpdatesStore.Request) {
        if updates.includesBots(request), bots.hasRunningWork || bots.botsOnOlderImage > 0 {
            confirming = request
        } else {
            updates.start(request)
        }
    }

    /// What a bots update stops and moves, named before it starts.
    private var botsUpdateWarning: String {
        var lines: [String] = []
        if bots.hasRunningWork {
            lines.append("Bots working now stop, and each is told its work was interrupted.")
        }
        if bots.botsOnOlderImage > 0 {
            lines.append("Some bots move to a new container image with new tools. Their files, home folders, browser sign-ins, and the packages they installed come along, and each bot gets a report of anything that didn't.")
        }
        lines.append("Each bot is snapshotted first and rolled back if its update fails.")
        return lines.joined(separator: " ")
    }

    // MARK: This Mac, then all your machines

    /// "Woven Matter 0.4.3".
    private var thisMacProduct: String {
        "Woven Matter \(thisMac?.appVersion ?? "")".trimmingCharacters(in: .whitespaces)
    }

    private static let thisMacAbout = "This updates the Woven Matter desktop app on this Mac."

    private var thisMacIsBehind: Bool { thisMacState.appUpdateAvailable }

    private var appsAvailable: Bool {
        model.machines.machines.contains { updates.state(of: $0.id).appUpdateAvailable }
    }

    private var harnessesAvailable: Bool {
        model.machines.machines.contains { (updates.state(of: $0.id).harnesses ?? []).contains(where: \.updateAvailable) }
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
                } else if updates.checkedAt != nil {
                    SettingsStatus("Up to date", tone: .good)
                }
                Button(updates.checking ? "Checking…" : "Check for updates") { Task { await updates.checkAll() } }
                    .buttonStyle(SettingsQuietButtonStyle())
                    // Usable while updates run: each check skips whatever is updating right now.
                    .disabled(updates.checking)
                if thisMacIsBehind, let thisMac {
                    Button("Update this Mac") { updates.start(.app(machineID: thisMac.id)) }
                        .buttonStyle(WovenPrimaryButtonStyle())
                        .disabled(!updates.canStart(.app(machineID: thisMac.id)))
                }
            }
            if updates.releaseError != nil {
                SettingsNote("The newest release couldn't be checked, so machines are compared with this Mac.")
            }
            let updater = DesktopUpdater.shared
            if let message = updater.waitingMessage {
                SettingsNote(message)
                if updater.canInterrupt {
                    Button("Stop work and update…") { confirmingInterruption = true }
                        .buttonStyle(SettingsQuietButtonStyle())
                        .alert("Stop current work?", isPresented: $confirmingInterruption) {
                            Button("Cancel", role: .cancel) {}
                            Button("Stop work and update", role: .destructive) { updater.interruptAndInstall() }
                        } message: {
                            Text("This interrupts active agent and bot work on this Mac to install Woven Matter.")
                        }
                }
            }
            if let error = updater.errorMessage { SettingsError(error) }
            ForEach(updates.failures, id: \.self) { SettingsError($0) }
        }
    }

    /// One kind of thing on every machine at once.
    private var allMachines: some View {
        SettingsSection {
            updateRow("Update everything", detail: "Update everything across all your machines.",
                      request: .everything, available: updates.anyUpdate)
            updateRow("Update just Woven Matter", detail: "Update just the Woven Matter apps across your machines.",
                      request: .apps, available: appsAvailable)
            updateRow("Update just the harnesses", detail: "Update just the harnesses across your machines.",
                      request: .harnesses, available: harnessesAvailable)
        }
    }

    /// A row whose Update button does what its title says. It waits only while everything it
    /// covers is already updating.
    private func updateRow(_ title: String, detail: String, request: UpdatesStore.Request, available: Bool,
                           accessibility: String? = nil) -> some View {
        let canStart = updates.canStart(request)
        let updating = updates.isUpdating(request)
        return SettingsRow(title: title, detail: detail) {
            if updating {
                ProgressView().controlSize(.small)
            } else if !available, updates.checkedAt != nil || updates.running {
                SettingsStatus("Up to date", tone: .good)
            }
            Button(updating ? "Updating…" : "Update") { start(request) }
                .buttonStyle(SettingsQuietButtonStyle())
                .disabled(!available || !canStart)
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
            ForEach(machineList) { machineRow($0) }
        }
    }

    private func hasBots(_ machine: Machine) -> Bool { model.bots.hostMachineID == machine.id }

    /// "Woven Matter 0.4.3 · Bots", the version it's on and whether its bots run there.
    private func machineSummary(_ machine: Machine) -> String {
        let product = machine.isThisMachine ? thisMacProduct
            : (machine.platform == .linux ? "Woven server" : "Woven Matter") + (machine.appVersion.map { " " + $0 } ?? "")
        return [product, hasBots(machine) ? "Bots" : nil].compactMap { $0 }.joined(separator: " · ")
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
            } else if state.hasUpdate {
                SettingsStatus("Update available", tone: .warning)
            } else {
                SettingsStatus("Up to date", tone: .good)
            }
        } content: {
            if !offline && !machine.syncs {
                SettingsNote("It runs another release, with a different library. Update the machine that's behind and they sync again.")
            }
            updateRow("Update everything on this machine", detail: everythingDetail(machine),
                      request: .machine(machine.id), available: !offline && state.hasUpdate,
                      accessibility: "Update everything on \(machine.name)")
            appRow(machine, state)
            if hasBots(machine) { botsRow(machine, state) }
            harnessRows(machine, state)
        }
    }

    private func everythingDetail(_ machine: Machine) -> String {
        let product = machine.platform == .linux ? "the Woven server" : "Woven Matter"
        guard hasBots(machine) else { return "Updates \(product) and every harness on this machine." }
        return "Updates \(product), the bots and every harness on this machine. When \(product) updates too, the bots wait: update them once it has restarted."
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
            else if outdated { SettingsStatus("Update available", tone: .warning) }
            else if !machine.isThisMachine || updates.checkedAt != nil { SettingsStatus("Up to date", tone: .good) }
            Button(state.updatingApp ? "Updating…" : "Update") { start(request) }
                .buttonStyle(SettingsQuietButtonStyle())
                .disabled(!outdated || state.appWaitsForThisMac || !updates.canStart(request))
                .accessibilityLabel("Update just Woven Matter on \(machine.isThisMachine ? "this Mac" : machine.name)")
        }
    }

    // MARK: Bots

    /// The bots on the machine they run on: their containers and tools, which their runtime
    /// updates, apart from Woven Matter. They have no version of their own.
    @ViewBuilder private func botsRow(_ machine: Machine, _ state: UpdatesStore.MachineState) -> some View {
        let request = UpdatesStore.Request.bots(machineID: machine.id)
        let updating = state.updatingBots
        // Woven Matter restarts this machine's bots runtime as it updates, so the bots wait for it.
        let waiting = state.updatingApp && !updating
        let product = machine.platform == .linux ? "the Woven server" : "Woven Matter"
        SettingsRow(title: "Update just the bots",
                    detail: waiting ? "Your bots update once \(product) has finished updating here."
                        : "This updates your bots: their container image and tools. It stops their running work, snapshots each bot, and rolls back any bot whose update fails.") {
            if updating {
                ProgressView().controlSize(.small)
                SettingsStatus("Updating", tone: .neutral)
            } else if !bots.isConnected {
                SettingsStatus(BotMachineText.state(bots), tone: BotMachineText.tone(bots))
            } else if !bots.updateStatusRead {
                ProgressView().controlSize(.small)
                SettingsStatus("Checking", tone: .neutral)
            } else if bots.botsToUpdate == nil {
                SettingsStatus("Nothing to update", tone: .neutral)
            } else if state.botsUpdateAvailable {
                SettingsStatus("Update available", tone: .warning)
            } else {
                SettingsStatus("Up to date", tone: .good)
            }
            Button(updating ? "Updating…" : "Update") { start(request) }
                .buttonStyle(SettingsQuietButtonStyle())
                .disabled(!updates.includesBots(request) || !updates.canStart(request))
                .accessibilityLabel("Update just the bots on \(machine.isThisMachine ? "this Mac" : machine.name)")
        }
        if updating, let progress = bots.progress {
            let bot = progress.botID.flatMap { id in bots.bots.first { $0.id == id }?.name }
            SettingsNote([bot, progress.text].compactMap { $0 }.joined(separator: ": "))
        }
        ForEach(Array(bots.updateFailures.enumerated()), id: \.offset) { SettingsError($0.element) }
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
                if active || harness.checking { ProgressView().controlSize(.small) }
                SettingsStatus(active ? "Updating" : harness.checking ? "Checking"
                               : harness.updateAvailable ? "Update available" : "Up to date",
                               tone: active || harness.checking ? .neutral : harness.updateAvailable ? .warning : .good)
                if harness.updateAvailable {
                    Button("Update") { updates.start(request) }
                        .buttonStyle(SettingsQuietButtonStyle())
                        .disabled(active || !updates.canStart(request))
                        .accessibilityLabel("Update \(harness.name) on \(machine.isThisMachine ? "this Mac" : machine.name)")
                }
            }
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
