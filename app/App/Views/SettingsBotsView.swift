import SwiftUI
import WovenProtocol

/// Settings → Bots: the one machine bots run on, moving them to another, and a link to
/// Settings → Updates when versions differ. Below them, the host's profiles, bots and
/// teams, and sign-ins. The chosen machine opens its own page for status and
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
    var onOpenAccounts: (String) -> Void = { _ in }

    private var bots: BotsStore { model.bots }
    /// A chosen machine, waiting for confirmation.
    @State private var pendingHost: String?
    @State private var choosing = false

    var body: some View {
        SettingsPage(
            title: "Channels",
            detail: "Run channels on this Mac, or on another Mac or Linux machine on your tailnet.",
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
        .task { await bots.refresh() }
        .confirmationDialog(confirmationTitle, isPresented: Binding(
            get: { pendingHost != nil }, set: { if !$0 { pendingHost = nil } }
        ), titleVisibility: .visible) {
            Button(host == nil ? "Run channels there" : "Move channels") {
                let target = pendingHost
                let moving = host != nil
                pendingHost = nil
                choosing = true
                Task {
                    if let target { if moving { await bots.transfer(to: target) } else { await bots.chooseHost(target) } }
                    choosing = false
                }
            }
            Button("Cancel", role: .cancel) { pendingHost = nil }
        } message: {
            Text(host == nil ? "Channels start there." : "Channels stop here and start there with their folders and conversations.")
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
        SettingsSection(title: "Where channels run", detail: "Channels run on one machine.") {
            // There is one set of bots: once they have a machine, choosing another moves them there.
            SettingsRow(title: "Run channels on") {
                if choosing || bots.transfer != nil { ProgressView().controlSize(.small) }
                SettingsPicker("Run channels on", selection: Binding(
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
        }
    }

    /// The host's profiles, bots and teams, and the sign-ins its bots use.
    @ViewBuilder private func contentSection(_ machine: Machine) -> some View {
        SettingsSection {
            if bots.isConnected {
                SettingsSummaryLink(title: PiBotSettingsSection.profiles.title, value: "Models, fallbacks, and thread titles") {
                    onOpenSection(machine.id, .profiles)
                }
                SettingsSummaryLink(title: PiBotSettingsSection.bots.title,
                                    value: bots.bots.count == 1 ? "1 channel" : "\(bots.bots.count) channels") {
                    onOpenSection(machine.id, .bots)
                }
            }
            // Bots use the subscriptions and API keys of the machine they run on.
            SettingsSummaryLink(title: "Subscriptions & API Keys",
                                detail: machine.isThisMachine ? "The sign-ins your channels use." : "Sign in for your channels on \(machine.name).") {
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
        return host == nil ? "Run channels on \(name)?" : "Move channels to \(name)?"
    }
}

// MARK: - One machine

/// The bots' host: its status. Its profiles, bots and teams, and sign-ins are on the main
/// Bots page; the bots update with Woven Matter.
struct SettingsBotsMachineView: View {
    @Bindable var bots: BotsStore
    let machineID: String
    var reservesRailControlSpace = false
    let onBack: () -> Void

    private var machine: Machine? { bots.hostMachine.flatMap { $0.id == machineID ? $0 : nil } }

    var body: some View {
        SettingsPage(
            title: machine == nil ? "Machine" : bots.displayName,
            detail: machine.map { _ in BotMachineText.summary(bots) },
            reservesRailControlSpace: reservesRailControlSpace,
            backTitle: "Channels",
            onBack: onBack
        ) {
            if let machine {
                statusSection(machine)
            } else {
                SettingsEmpty(bots.loadError ?? "That machine isn't connected.")
            }
        }
        .task { await bots.refresh() }
    }

    private func statusSection(_ machine: Machine) -> some View {
        SettingsSection {
            SettingsRow(title: "Status") {
                if bots.state == .starting { ProgressView().controlSize(.small) }
                SettingsStatus(BotMachineText.state(bots), tone: BotMachineText.tone(bots))
            }
            if let message = bots.message {
                if bots.state == .failed { SettingsError(message) } else { SettingsNote(message) }
            }
        }
    }
}

// MARK: - Shared

/// How Settings names the bots' state and contents.
@MainActor
enum BotMachineText {
    static func state(_ bots: BotsStore) -> String {
        switch bots.state {
        case .off: "Off"
        case .starting: "Starting"
        case .ready: "Running"
        case .unreachable: "Unavailable"
        case .failed: "Failed"
        case .transferring: "Moving"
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
            parts.append(bots.bots.count == 1 ? "1 channel" : "\(bots.bots.count) channels")
        }
        return parts.joined(separator: " · ")
    }

    /// Where a transfer is: the step, and how much is sent while copying.
    static func transfer(_ transfer: BotsTransferProgress, bots: BotsStore, machines: [Machine]) -> String {
        let name = machines.first { $0.id == transfer.targetMachineID }.map { $0.isThisMachine ? "this Mac" : $0.name } ?? "the other machine"
        let step = switch transfer.phase {
        case .stopping: "Stopping channels"
        case .exporting: "Writing out channel folders"
        case .copying: "Copying to \(name)"
        case .starting: "Starting channels on \(name)"
        case .removing: "Removing channels from \(bots.displayName)"
        }
        guard transfer.phase == .copying, let sent = transfer.bytesSent, let total = transfer.bytesTotal, total > 0 else {
            return step + "…"
        }
        let format = ByteCountFormatter()
        return "\(step): \(format.string(fromByteCount: sent)) of \(format.string(fromByteCount: total))"
    }
}
