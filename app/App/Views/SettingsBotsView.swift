import SwiftUI
import WovenProtocol

/// Settings → Channels: the machines channels run on, each opening its own status page,
/// and a link to Settings → Updates when versions differ. Below them, the profiles,
/// channels and sign-ins every channel shares. With no channel yet, it starts the first
/// on the machine chosen. What channels may do through Woven MCP lives in Settings → Woven MCP.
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
    /// The machine the first channel starts on.
    @State private var firstMachineID = ""
    @State private var starting = false

    var body: some View {
        SettingsPage(
            title: "Channels",
            detail: "Run channels on this Mac, or on another Mac or Linux machine on your tailnet.",
            reservesRailControlSpace: reservesRailControlSpace,
            backTitle: backTitle,
            onBack: onBack
        ) {
            UpdatesStatusLink(updates: model.updates, onOpen: onOpenUpdates)
            if bots.hasChannels {
                whereSection
                if bots.isConnected { SettingsBotsUserName(bots: bots) }
                SettingsSection {
                    SettingsSummaryLink(title: "Woven MCP access", value: bots.toolsPaused ? "Off" : "On", action: onOpenWovenMCP)
                }
                contentSection
            } else if bots.hasLoadedBots {
                firstSection
            }
        }
        .task { await bots.refresh() }
    }

    // MARK: Where channels run

    /// Machines a channel can start on: this Mac first, then the others that are online.
    private var candidates: [Machine] { bots.machineChoices.filter(\.isOnline) }

    private var firstSection: some View {
        SettingsSection(title: "Where channels run", detail: "Each channel runs on one machine.") {
            SettingsRow(title: "Run the first channel on") {
                if starting { ProgressView().controlSize(.small) }
                SettingsPicker("Run the first channel on", selection: Binding(
                    get: { candidates.contains { $0.id == firstMachineID } ? firstMachineID : candidates.first?.id ?? "" },
                    set: { firstMachineID = $0 }
                ), options: candidates.map(\.id)) { id in
                    candidates.first { $0.id == id }.map(label) ?? id
                }
                .disabled(starting)
                Button("Start channels") {
                    guard let machine = candidates.first(where: { $0.id == firstMachineID }) ?? candidates.first else { return }
                    starting = true
                    Task {
                        _ = await bots.createBot(name: "Channel", on: machine.id, first: true)
                        starting = false
                    }
                }
                .disabled(starting || candidates.isEmpty)
            }
            if let error = bots.loadError { SettingsError(error) }
        }
    }

    private var whereSection: some View {
        SettingsSection(title: "Where channels run", detail: "Each channel runs on one machine.") {
            ForEach(bots.channelMachines, id: \.self) { machineID in
                let machine = bots.machine(machineID)
                SettingsDestinationRow(
                    title: bots.displayName(of: machineID),
                    detail: BotMachineText.summary(bots, machineID: machineID),
                    status: BotMachineText.state(bots, machineID: machineID),
                    statusTone: BotMachineText.tone(bots, machineID: machineID),
                    icon: { LucideIcon(glyph: machine?.platform == .linux ? .container : .monitor, size: 15) },
                    action: { onOpenMachine(machineID) }
                )
            }
            if let error = bots.loadError { SettingsError(error) }
        }
    }

    /// The profiles and channels every machine shares, and the sign-ins each machine's channels use.
    @ViewBuilder private var contentSection: some View {
        SettingsSection {
            if let machineID = bots.settingsMachineID {
                SettingsSummaryLink(title: PiBotSettingsSection.profiles.title, value: "Models, fallbacks, and thread titles") {
                    onOpenSection(machineID, .profiles)
                }
                SettingsSummaryLink(title: PiBotSettingsSection.bots.title,
                                    value: bots.bots.count == 1 ? "1 channel" : "\(bots.bots.count) channels") {
                    onOpenSection(machineID, .bots)
                }
            }
            // Channels use the subscriptions and API keys of the machine they run on.
            ForEach(bots.channelMachines, id: \.self) { machineID in
                let machine = bots.machine(machineID)
                SettingsSummaryLink(title: "Subscriptions & API Keys",
                                    detail: machine?.isThisMachine != false ? "The sign-ins your channels use."
                                        : "Sign in for your channels on \(machine?.name ?? "that machine").") {
                    onOpenAccounts(machineID)
                }
            }
        }
    }

    private func label(_ machine: Machine) -> String {
        machine.isThisMachine ? "This Mac" : machine.name + (machine.platform == .linux ? " (Linux)" : "")
    }
}

// MARK: - One machine

/// A machine that runs channels: its status. The profiles, channels and sign-ins are on the
/// main Channels page; the channels update with Woven Matter.
struct SettingsBotsMachineView: View {
    @Bindable var bots: BotsStore
    let machineID: String
    var reservesRailControlSpace = false
    let onBack: () -> Void

    private var machine: Machine? { bots.machine(machineID) }

    var body: some View {
        SettingsPage(
            title: machine == nil ? "Machine" : bots.displayName(of: machineID),
            detail: machine.map { _ in BotMachineText.summary(bots, machineID: machineID) },
            reservesRailControlSpace: reservesRailControlSpace,
            backTitle: "Channels",
            onBack: onBack
        ) {
            if machine != nil {
                statusSection
            } else {
                SettingsEmpty(bots.loadError ?? "That machine isn't connected.")
            }
        }
        .task { await bots.refresh() }
    }

    private var statusSection: some View {
        let state = bots.state(of: machineID)
        return SettingsSection {
            SettingsRow(title: "Status") {
                if state == .starting { ProgressView().controlSize(.small) }
                SettingsStatus(BotMachineText.state(bots, machineID: machineID), tone: BotMachineText.tone(bots, machineID: machineID))
            }
            if let message = bots.message(of: machineID) {
                if state == .failed { SettingsError(message) } else { SettingsNote(message) }
            }
        }
    }
}

// MARK: - Shared

/// How Settings names a machine's channels' state and contents.
@MainActor
enum BotMachineText {
    static func state(_ bots: BotsStore, machineID: String) -> String {
        switch bots.state(of: machineID) {
        case .off: "Off"
        case .starting: "Starting"
        case .ready: "Running"
        case .unreachable: "Unavailable"
        case .failed: "Failed"
        }
    }

    static func tone(_ bots: BotsStore, machineID: String) -> SettingsStatusTone {
        switch bots.state(of: machineID) {
        case .ready: .good
        case .off, .starting: .neutral
        case .unreachable, .failed: .warning
        }
    }

    /// The operating system the channels run on, and how many channels run there. No versions:
    /// a machine that needs updating says so in its status and Settings → Updates.
    static func summary(_ bots: BotsStore, machineID: String) -> String {
        var parts = [bots.machine(machineID)?.platform.displayName ?? "Mac"]
        if bots.hasLoadedBots {
            let count = bots.bots.filter { $0.machineID == machineID }.count
            parts.append(count == 1 ? "1 channel" : "\(count) channels")
        }
        return parts.joined(separator: " · ")
    }
}
