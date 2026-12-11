import SwiftUI
import WovenProtocol

/// Settings → Bots: the one machine the bots run on, moving them to another, and how much of
/// it they may use. What its container engine needs shows here only when it needs something.
struct SettingsBotsWhereSection: View {
    @Bindable var model: ApplicationModel
    let onOpenResources: () -> Void

    private var bots: BotsStore { model.bots }
    /// A chosen machine, waiting for confirmation.
    @State private var pendingHost: String?
    @State private var choosing = false
    /// The password sheet, while sudo on a machine asks for one.
    @State private var enginePassword: BotsEnginePasswordRequest?
    @State private var engineError: String?
    /// Install or Update was chosen and the server has not said it is under way yet.
    @State private var startingEngine = false

    private var host: Machine? { bots.hostMachine }

    /// This Mac, then the other Woven machines that are online.
    private var candidates: [Machine] {
        model.machines.machines.filter { $0.isThisMachine || $0.isOnline }
    }

    var body: some View {
        SettingsSection {
            machineRow
            if let transfer = bots.transfer { SettingsNote(BotMachineText.transfer(transfer, bots: bots, machines: candidates)) }
            if let host { engineRows(host) }
            if let error = bots.transferError ?? bots.loadError { SettingsError(error) }
            if let host, bots.state != .unreachable, !host.isThisMachine || bots.state != .off {
                SettingsDestinationRow(
                    title: "Resource limits",
                    value: BotMachineText.resources(bots),
                    icon: { LucideIcon(glyph: .cpu, size: 15) },
                    action: onOpenResources
                )
            }
            leftEngineRows
            if let engineError { SettingsError(engineError) }
        }
        .task {
            await bots.refresh()
            await bots.loadLeftEngines()
        }
        .sheet(item: $enginePassword) { request in
            BotsEnginePasswordSheet(request: request, perform: { password in
                if request.action == .remove {
                    try await bots.removeLeftEngine(on: request.machineID, password: password)
                    return
                }
                try await bots.setUpEngine(request.action, password: password, on: request.machineID)
                // The engine the bots are moving to, then the move.
                guard request.movingBots else { return }
                let target = request.machineID
                choosing = true
                Task {
                    await bots.transfer(to: target)
                    choosing = false
                }
            }, onClose: { enginePassword = nil })
        }
        // The sheet is for the machine it names: it goes when the bots go elsewhere.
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

    // MARK: The machine

    private var machineRow: some View {
        BotSettingsIconRow(title: "Run bots on", detail: host == nil ? "This Mac, or another machine on your tailnet." : nil,
                           glyph: host?.platform == .linux ? .container : .monitor) {
            if host != nil {
                if choosing || bots.transfer != nil || bots.state == .starting || bots.updating || startingEngine
                    || bots.engineSetup?.running == true {
                    ProgressView().controlSize(.small)
                }
                SettingsStatus(BotMachineText.state(bots), tone: BotMachineText.tone(bots))
            }
            // There is one set of bots: once they have a machine, choosing another moves them there.
            SettingsPicker("Run bots on", selection: Binding(
                get: { host?.id ?? "" },
                set: { if !$0.isEmpty, $0 != host?.id { pendingHost = $0 } }
            ), options: (host == nil ? [""] : []) + candidates.map(\.id)) { id in
                if id.isEmpty { return "Choose a machine" }
                return candidates.first { $0.id == id }.map(label) ?? (id == host?.id ? bots.displayName : id)
            }
            .disabled(choosing || bots.transfer != nil || (host != nil && bots.state == .unreachable))
        }
    }

    private func label(_ machine: Machine) -> String { machine.isThisMachine ? "This Mac" : machine.name }

    private var confirmationTitle: String {
        guard let pendingHost else { return "" }
        let name = candidates.first { $0.id == pendingHost }.map(label) ?? "this machine"
        return host == nil ? "Run bots on \(name)?" : "Move bots to \(name)?"
    }

    // MARK: Its container engine

    @ViewBuilder private func engineRows(_ machine: Machine) -> some View {
        let setup = bots.engineSetup
        if let setup, setup.action != .remove {
            SettingsRow(title: "Container engine", detail: BotMachineText.engine(setup)) {
                if !setup.running {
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
            }
        }
        // The engine's row says what a missing or changing engine means.
        if let message = bots.message, setup?.running != true, setup?.action != .install {
            if bots.state == .failed { SettingsError(message) } else { SettingsNote(message) }
        }
        if let error = bots.engineError { SettingsError(error) }
        if let progress = bots.progress, bots.updating || progress.failed {
            let bot = progress.botID.flatMap { id in bots.bots.first { $0.id == id }?.name }
            SettingsNote([bot, progress.text].compactMap { $0 }.joined(separator: ": "))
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

    /// The bots moved away and their engine stayed: sudo there asked for a password, or removing it failed.
    private var leftEngineRows: some View {
        ForEach(model.machines.machines.filter { bots.leftEngines[$0.id] != nil }) { machine in
            SettingsRow(title: "Bots' engine on \(machine.name)", detail: "No longer used. Removing it frees its disk space.") {
                if bots.removingEngines.contains(machine.id) { ProgressView().controlSize(.small) }
                Button("Remove") { removeLeftEngine(machine) }
                    .buttonStyle(SettingsQuietButtonStyle())
                    .disabled(bots.removingEngines.contains(machine.id))
            }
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
}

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

    /// What a missing or changing container engine means.
    static func engine(_ setup: BotsEngineSetup) -> String {
        switch (setup.action, setup.running) {
        case (.install, false): "Bots need it to run. Downloads about 100 MB and can take a few minutes."
        case (.install, true): "Installing. This can take a few minutes."
        case (.update, false): "A newer one is ready. Updating stops running bot work."
        case (.update, true): "Updating."
        case (.remove, _): "Removing."
        }
    }

    static func tone(_ bots: BotsStore) -> SettingsStatusTone {
        switch bots.state {
        case .ready: .good
        case .off, .starting, .transferring: .neutral
        case .unreachable, .failed: .warning
        }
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

    /// The caps on the bots' memory and disk.
    static func resources(_ bots: BotsStore) -> String {
        guard let capacity = bots.capacity else { return "Memory and disk" }
        let resources = bots.resources ?? BotResourcePolicy.defaults(for: capacity)
        func amount(_ bytes: Int64?, _ name: String) -> String {
            bytes == nil ? "No \(name) cap" : BotResourcePolicy.format(bytes) + " " + name
        }
        return amount(resources.poolBytes, "memory") + " · " + amount(resources.diskBytes, "disk")
    }
}
