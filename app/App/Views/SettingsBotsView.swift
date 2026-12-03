import SwiftUI
import WovenProtocol

/// Settings → Bots: the one machine bots run on, moving them to another, and a link to
/// Settings → Updates when versions differ. Below them, the host's profiles, bots and
/// teams, resources, and sign-ins. The chosen machine opens its own page for status and
/// maintenance; what bots may do through Woven MCP lives in Settings → Woven MCP.
struct SettingsBotsView: View {
    @Bindable var model: ApplicationModel
    var reservesRailControlSpace = false
    var backTitle = "Settings"
    let onBack: () -> Void
    let onOpenMachine: (String) -> Void
    var onOpenWovenMCP: () -> Void = {}
    var onOpenUpdates: () -> Void = {}
    var onOpenSection: (String, PiBotSettingsSection) -> Void = { _, _ in }
    var onOpenResources: (String) -> Void = { _ in }
    var onOpenAccounts: (String) -> Void = { _ in }

    private var bots: BotsStore { model.bots }
    /// A chosen machine, waiting for confirmation.
    @State private var pendingHost: String?
    @State private var choosing = false
    /// The password sheet, while sudo on a machine the bots left asks for one.
    @State private var enginePassword: BotsEnginePasswordRequest?
    @State private var engineError: String?

    var body: some View {
        SettingsPage(
            title: "Bots",
            detail: "Run bots on this Mac, or on another Mac or Linux machine on your tailnet.",
            reservesRailControlSpace: reservesRailControlSpace,
            backTitle: backTitle,
            onBack: onBack
        ) {
            UpdatesStatusLink(updates: model.updates, onOpen: onOpenUpdates)
            whereSection
            if host != nil {
                SettingsBotsYouAndForum(bots: bots)
                SettingsSection {
                    SettingsSummaryLink(title: "Woven MCP access", value: bots.toolsPaused ? "Off" : "On", action: onOpenWovenMCP)
                }
            }
            if let host, !host.isThisMachine || bots.state != .off { contentSection(host) }
        }
        .task {
            await bots.refresh()
            await bots.loadLeftEngines()
        }
        .sheet(item: $enginePassword) { request in
            BotsEnginePasswordSheet(request: request, perform: { password in
                if request.action == .remove {
                    try await bots.removeLeftEngine(on: request.machineID, password: password)
                } else {
                    // The engine the bots are moving to, then the move.
                    try await bots.setUpEngine(request.action, password: password, on: request.machineID)
                    let target = request.machineID
                    choosing = true
                    Task {
                        await bots.transfer(to: target)
                        choosing = false
                    }
                }
            }, onClose: { enginePassword = nil })
        }
        .onChange(of: bots.hostMachineID) { _, _ in enginePassword = nil }
        .confirmationDialog(confirmationTitle, isPresented: Binding(
            get: { pendingHost != nil }, set: { if !$0 { pendingHost = nil } }
        ), titleVisibility: .visible) {
            Button(host == nil ? "Run bots there" : "Move bots") {
                let target = pendingHost
                let moving = host != nil
                pendingHost = nil
                choosing = true
                Task {
                    if let target { if moving { await moveBots(to: target) } else { await bots.chooseHost(target) } }
                    choosing = false
                }
            }
            Button("Cancel", role: .cancel) { pendingHost = nil }
        } message: {
            Text(host == nil ? "Bots start there." : "Bots stop here and start there with their files and conversations.")
        }
    }

    // MARK: Where bots run

    /// The host, once one is chosen.
    private var host: Machine? { bots.hostMachine }

    /// This Mac, then the other Woven machines that are online.
    private var candidates: [Machine] {
        model.machines.machines.filter { $0.isThisMachine || $0.isOnline }
    }

    private var whereSection: some View {
        SettingsSection(title: "Where bots run", detail: "Bots run on one machine.") {
            // There is one set of bots: once they have a machine, choosing another moves them there.
            SettingsRow(title: "Run bots on") {
                if choosing || bots.transfer != nil { ProgressView().controlSize(.small) }
                SettingsPicker("Run bots on", selection: Binding(
                    get: { host?.id ?? "" },
                    set: { if !$0.isEmpty, $0 != host?.id { pendingHost = $0 } }
                ), options: (host == nil ? [""] : []) + candidates.map(\.id)) { id in
                    id.isEmpty ? "Off" : candidates.first { $0.id == id }.map(label) ?? id
                }
                .disabled(choosing || bots.transfer != nil || (host != nil && bots.state == .unreachable))
            }
            if let transfer = bots.transfer { SettingsNote(BotMachineText.transfer(transfer, bots: bots, machines: candidates)) }
            if let host {
                SettingsDestinationRow(
                    title: bots.displayName,
                    detail: BotMachineText.summary(bots),
                    status: BotMachineText.state(bots),
                    statusTone: BotMachineText.tone(bots),
                    icon: { LucideIcon(glyph: host.platform == .linux ? .container : .monitor, size: 15) },
                    action: { onOpenMachine(host.id) }
                )
            }
            if let error = bots.transferError ?? bots.loadError { SettingsError(error) }
            // The bots moved away and their engine stayed: sudo there asked for a password, or removing it failed.
            ForEach(model.machines.machines.filter { bots.leftEngines[$0.id] != nil }) { machine in
                SettingsRow(title: "Bots' engine on \(machine.name)",
                            detail: "Bots no longer run there. Removing their container engine frees its disk space.") {
                    if bots.removingEngines.contains(machine.id) { ProgressView().controlSize(.small) }
                    Button("Remove") { removeLeftEngine(machine) }
                        .buttonStyle(SettingsQuietButtonStyle())
                        .disabled(bots.removingEngines.contains(machine.id))
                }
            }
            if let engineError { SettingsError(engineError) }
        }
    }

    /// A Linux machine without its container engine, or with an older one, gets it first:
    /// without a password, else through the sheet when sudo asks, which then moves them. The
    /// bots stop only once the target has said its engine is ready.
    private func moveBots(to target: String) async {
        engineError = nil
        if let machine = candidates.first(where: { $0.id == target }), machine.platform == .linux {
            let setup: BotsEngineSetup?
            do {
                setup = try await bots.engineSetup(on: target)
            } catch let error as ProtocolError {
                // Its engine is another account's or does not answer: it says why.
                return engineError = "\(machine.name) can't run your bots yet, so they stay here. \(error.message)"
            } catch {
                return engineError = "\(machine.name) couldn't say whether it is ready for your bots, so they stay here. Try again."
            }
            guard let setup, setup.action != .remove else { return await bots.transfer(to: target) }
            let request = BotsEnginePasswordRequest(machineID: target, machineName: machine.name, action: setup.action,
                                                    movingBots: true)
            do {
                try await bots.setUpEngine(setup.action, password: nil, on: target)
            } catch let error as ProtocolError where error.code == .passwordNeeded {
                return enginePassword = request
            } catch {
                return engineError = (error as? ProtocolError)?.message ?? error.localizedDescription
            }
        }
        await bots.transfer(to: target)
    }

    /// Without a password first, then through the sheet when sudo asks for one.
    private func removeLeftEngine(_ machine: Machine) {
        engineError = nil
        let request = BotsEnginePasswordRequest(machineID: machine.id, machineName: machine.name, action: .remove)
        Task {
            do {
                try await bots.removeLeftEngine(on: machine.id, password: nil)
            } catch let error as ProtocolError where error.code == .passwordNeeded {
                enginePassword = request
            } catch {
                engineError = (error as? ProtocolError)?.message ?? error.localizedDescription
            }
        }
    }

    /// The host's profiles, bots and teams, resources, and the sign-ins its bots use.
    @ViewBuilder private func contentSection(_ machine: Machine) -> some View {
        SettingsSection {
            if bots.isConnected {
                SettingsSummaryLink(title: PiBotSettingsSection.profiles.title, value: "Models, fallbacks, and thread titles") {
                    onOpenSection(machine.id, .profiles)
                }
                SettingsSummaryLink(title: PiBotSettingsSection.bots.title,
                                    value: bots.bots.count == 1 ? "1 bot" : "\(bots.bots.count) bots") {
                    onOpenSection(machine.id, .bots)
                }
            }
            if bots.state != .unreachable {
                SettingsSummaryLink(title: "Resources", value: BotMachineText.resources(bots), action: { onOpenResources(machine.id) })
            }
            // Bots use the subscriptions and API keys of the machine they run on.
            SettingsSummaryLink(title: "Subscriptions & API Keys",
                                detail: machine.isThisMachine ? "The sign-ins your bots use." : "Sign in for your bots on \(machine.name).") {
                onOpenAccounts(machine.id)
            }
        }
    }

    private func label(_ machine: Machine) -> String {
        machine.isThisMachine ? "This Mac" : machine.name + (machine.platform == .linux ? " (Linux)" : "")
    }

    private var confirmationTitle: String {
        guard let pendingHost else { return "" }
        let name = candidates.first { $0.id == pendingHost }.map(label) ?? "this machine"
        return host == nil ? "Run bots on \(name)?" : "Move bots to \(name)?"
    }
}

// MARK: - One machine

/// The bots' host: status and maintenance. Its profiles, bots and teams, resources, and
/// sign-ins are on the main Bots page.
struct SettingsBotsMachineView: View {
    @Bindable var bots: BotsStore
    let machineID: String
    var reservesRailControlSpace = false
    let onBack: () -> Void
    @State private var confirmingImageMove = false
    /// The password sheet, while sudo there asks for one.
    @State private var enginePassword: BotsEnginePasswordRequest?
    /// Install or Update was chosen and the server has not said it is under way yet.
    @State private var startingEngine = false

    private var machine: Machine? { bots.hostMachine.flatMap { $0.id == machineID ? $0 : nil } }

    var body: some View {
        SettingsPage(
            title: machine == nil ? "Machine" : bots.displayName,
            detail: machine.map { _ in BotMachineText.summary(bots) },
            reservesRailControlSpace: reservesRailControlSpace,
            backTitle: "Bots",
            onBack: onBack
        ) {
            if let machine {
                statusSection(machine)
            } else {
                SettingsEmpty(bots.loadError ?? "That machine isn't connected.")
            }
        }
        .task { await bots.refresh() }
        .confirmationDialog("Move bots to the new container image?", isPresented: $confirmingImageMove,
                            titleVisibility: .visible) {
            Button("Update bots") { Task { await bots.updateBots() }; confirmingImageMove = false }
            Button("Cancel", role: .cancel) { confirmingImageMove = false }
        } message: {
            let count = bots.botsOnOlderImage
            Text("\(count == 1 ? "1 bot moves" : "\(count) bots move") to a new container image with new tools. Their files, home folders, browser sign-ins, and the packages they installed come along, and each bot gets a report of anything that didn't. Each bot is snapshotted first and rolled back if the update fails.")
        }
        .sheet(item: $enginePassword) { request in
            BotsEnginePasswordSheet(request: request, perform: { password in
                try await bots.setUpEngine(request.action, password: password, on: request.machineID)
            }, onClose: { enginePassword = nil })
        }
        // The sheet stays through the reply, so a refused password shows in it. It is for
        // the machine it names: it goes when the bots go elsewhere.
        .onChange(of: bots.hostMachineID) { _, host in
            if enginePassword?.machineID != host { enginePassword = nil }
        }
    }

    /// Install or Update: without a password first, then through the sheet when sudo asks.
    private func setUpEngine(_ setup: BotsEngineSetup, on machine: Machine) {
        let request = BotsEnginePasswordRequest(machineID: machine.id, machineName: bots.displayName, action: setup.action)
        startingEngine = true
        Task {
            defer { startingEngine = false }
            do {
                try await bots.setUpEngine(setup.action, password: nil, on: machine.id)
            } catch let error as ProtocolError where error.code == .passwordNeeded {
                enginePassword = request
            } catch {}
        }
    }

    private func statusSection(_ machine: Machine) -> some View {
        let setup = bots.engineSetup
        return SettingsSection {
            SettingsRow(title: "Status") {
                if bots.state == .starting || bots.updating || setup?.running == true || startingEngine {
                    ProgressView().controlSize(.small)
                }
                SettingsStatus(BotMachineText.state(bots), tone: BotMachineText.tone(bots))
                if let setup, !setup.running, setup.action != .remove {
                    if setup.action == .install {
                        Button("Install") { setUpEngine(setup, on: machine) }
                            .buttonStyle(WovenPrimaryButtonStyle())
                            .disabled(startingEngine)
                    } else {
                        Button("Update") { setUpEngine(setup, on: machine) }
                            .buttonStyle(SettingsQuietButtonStyle())
                            .disabled(startingEngine)
                    }
                }
                if bots.isConnected {
                    Menu("Manage") {
                        Button(bots.updating ? "Updating bots…" : "Update bots") {
                            // Moving bots to a new image replaces their containers: ask first.
                            if bots.botsOnOlderImage > 0 { confirmingImageMove = true }
                            else { Task { await bots.updateBots() } }
                        }
                        .disabled(bots.updating)
                    }
                    .menuStyle(.button)
                    .fixedSize()
                    .buttonStyle(SettingsQuietButtonStyle())
                }
            }
            if let setup { SettingsNote(BotMachineText.engine(setup)) }
            // The engine's note says what a missing or changing engine means.
            if let message = bots.message, setup?.running != true, setup?.action != .install {
                if bots.state == .failed { SettingsError(message) } else { SettingsNote(message) }
            }
            if let error = bots.engineError { SettingsError(error) }
            if let progress = bots.progress {
                let bot = progress.botID.flatMap { id in bots.bots.first { $0.id == id }?.name }
                SettingsNote([bot, progress.text].compactMap { $0 }.joined(separator: ": "))
            }
            if bots.isConnected {
                SettingsNote("Update bots stops running work, snapshots each bot, moves it to the current container image if it is on an older one, updates it, and rolls back on failure.")
            }
        }
    }
}

// MARK: - Shared

/// How Settings names the bots' state, contents, and resources.
@MainActor
enum BotMachineText {
    static func state(_ bots: BotsStore) -> String {
        if let setup = bots.engineSetup {
            if setup.running {
                switch setup.action {
                case .install: return "Installing"
                case .update: return "Updating"
                case .remove: return "Removing"
                }
            }
            if setup.action == .install, bots.state == .failed { return "Not installed" }
        }
        return switch bots.state {
        case .off: "Off"
        case .starting: "Starting"
        case .ready: "Running"
        case .unreachable: "Unavailable"
        case .failed: "Failed"
        case .transferring: "Moving"
        }
    }

    /// What a missing or changing container engine means, under the host's status.
    static func engine(_ setup: BotsEngineSetup) -> String {
        let sudo = " If sudo there asks for a password, you'll be asked for it."
        switch (setup.action, setup.running) {
        case (.install, false):
            return "Bots on Linux run in a container engine of Woven Matter's own, separate from any Docker you use. Installing it downloads Docker Engine (about 100 MB) and can take a few minutes." + sudo
        case (.install, true):
            return "Installing the bots' container engine. This downloads Docker Engine and can take a few minutes."
        case (.update, false):
            return "This release comes with a newer container engine. Bots keep running until you update it; updating can restart the engine, which stops running bot work." + sudo
        case (.update, true):
            return "Updating the bots' container engine."
        case (.remove, _):
            return "Removing the bots' container engine."
        }
    }

    static func tone(_ bots: BotsStore) -> SettingsStatusTone {
        switch bots.state {
        case .ready: .good
        case .off, .starting, .transferring: .neutral
        case .unreachable, .failed: .warning
        }
    }

    /// The operating system bots run on, and how many bots once it is ready. No versions: a
    /// machine that needs updating says so in its status and Settings → Updates.
    static func summary(_ bots: BotsStore) -> String {
        var parts = [bots.hostMachine?.platform.displayName ?? "Mac"]
        if bots.state == .ready, bots.hasLoadedBots {
            parts.append(bots.bots.count == 1 ? "1 bot" : "\(bots.bots.count) bots")
        }
        return parts.joined(separator: " · ")
    }

    /// Where a transfer is: the step, and how much is sent while copying.
    static func transfer(_ transfer: BotsTransferProgress, bots: BotsStore, machines: [Machine]) -> String {
        let name = machines.first { $0.id == transfer.targetMachineID }.map { $0.isThisMachine ? "this Mac" : $0.name } ?? "the other machine"
        let step = switch transfer.phase {
        case .stopping: "Stopping bots"
        case .exporting: "Writing out bot files"
        case .copying: "Copying to \(name)"
        case .starting: "Starting bots on \(name)"
        case .removing: "Removing bots from \(bots.displayName)"
        }
        guard transfer.phase == .copying, let sent = transfer.bytesSent, let total = transfer.bytesTotal, total > 0 else {
            return step + "…"
        }
        let format = ByteCountFormatter()
        return "\(step): \(format.string(fromByteCount: sent)) of \(format.string(fromByteCount: total))"
    }

    static func resources(_ bots: BotsStore) -> String {
        guard let resources = bots.resources else { return bots.capacity == nil ? "Loading…" : "Defaults" }
        func amount(_ bytes: Int64?, _ name: String) -> String {
            bytes == nil ? "No \(name) cap" : BotResourcePolicy.format(bytes) + " " + name
        }
        return amount(resources.poolBytes, "memory") + " · " + amount(resources.diskBytes, "disk")
    }
}
