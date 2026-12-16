import SwiftUI

/// The Channels page, opened from Home: New channel and your channels, each
/// followed on the machine it runs on through the shared `BotsStore`. A row
/// opens that channel's main chat and a chevron shows its threads; a main chat
/// or thread opens as its own page. On iPad the list sits beside the open chat.
struct BotsPage: View {
    @Bindable var model: MobileModel
    @Environment(\.horizontalSizeClass) private var sizeClass
    @Environment(\.wovenTheme) private var theme
    @State private var choosingMachine = false
    @State private var naming = false
    @State private var newName = ""
    @State private var newMachineID = ""
    /// On iPad, the chat beside the list; the first channel's until another is chosen.
    @State private var selection: BotTarget?

    private var bots: BotsStore { model.app.bots }
    /// Machines a new channel can start on. A device runs none.
    private var newBotMachines: [Machine] { bots.machineChoices.filter(\.isOnline) }

    var body: some View {
        Group {
            if bots.hasChannels {
                if sizeClass == .regular {
                    HStack(spacing: 0) {
                        list.frame(width: 340)
                        Rectangle().fill(theme.palette.border).frame(width: 0.5).ignoresSafeArea(edges: .bottom)
                        if let shown {
                            BotPage(model: model, target: shown, embedded: true)
                                .id(shown)
                                .frame(maxWidth: .infinity)
                        } else {
                            Spacer().frame(maxWidth: .infinity)
                        }
                    }
                } else {
                    list
                }
            } else {
                BotsEmptyState(model: model, canCreate: !newBotMachines.isEmpty, onNew: startNew)
            }
        }
        .navigationTitle("Channels")
        .navigationSubtitle(subtitle)
        .navigationBarTitleDisplayMode(.inline)
        .confirmationDialog("Runs on", isPresented: $choosingMachine, titleVisibility: .visible) {
            ForEach(newBotMachines) { machine in
                Button(machine.name) { name(on: machine.id) }
            }
        }
        .alert("New channel", isPresented: $naming) {
            TextField("Channel name", text: $newName)
            Button("Cancel", role: .cancel) {}
            Button("Create") { create() }
                .disabled(newName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
        .alert("Channels", isPresented: Binding(get: { bots.notice != nil }, set: { if !$0 { bots.notice = nil } })) {
            Button("OK", role: .cancel) { bots.notice = nil }
        } message: {
            Text(bots.notice ?? "")
        }
    }

    private var list: some View {
        BotsList(bots: bots, selected: sizeClass == .regular ? shown : nil,
                 canCreate: !newBotMachines.isEmpty, onNew: startNew, onOpen: open)
    }

    /// On iPad, the chat beside the list.
    private var shown: BotTarget? {
        if let selection, bots.bots.contains(where: { $0.id == selection.botID }) { return selection }
        return bots.bots.first.map { BotTarget(machineID: $0.machineID, botID: $0.id) }
    }

    /// How many channels there are, as the Mac's page says it.
    private var subtitle: String {
        // Until the channels load, a count of none would be wrong.
        guard bots.hasLoadedBots else { return "" }
        let count = bots.bots.count
        return "\(count) \(count == 1 ? "channel" : "channels")"
    }

    /// Shows a chat: beside the list on iPad, as its own page on iPhone.
    private func open(_ target: BotTarget) {
        if sizeClass == .regular {
            selection = target
        } else {
            model.open(bot: target)
        }
    }

    /// New channel asks where it runs when more than one machine could run it.
    private func startNew() {
        if newBotMachines.count > 1 {
            choosingMachine = true
        } else if let machine = newBotMachines.first {
            name(on: machine.id)
        }
    }

    private func name(on machineID: String) {
        newMachineID = machineID
        newName = ""
        naming = true
    }

    private func create() {
        let name = String(newName.trimmingCharacters(in: .whitespacesAndNewlines).prefix(80))
        let machineID = newMachineID
        guard !name.isEmpty, !machineID.isEmpty else { return }
        // The person's first channel greets them and helps choose a model.
        let first = bots.hasLoadedBots && !bots.hasChannels
        Task {
            if let bot = await bots.createBot(name: name, on: machineID, first: first) {
                open(BotTarget(machineID: machineID, botID: bot.id))
            }
        }
    }
}

/// Before there are any channels: what they are, and New channel once a
/// machine that can run one is connected; with none, the way to connect one.
private struct BotsEmptyState: View {
    @Bindable var model: MobileModel
    let canCreate: Bool
    let onNew: () -> Void

    var body: some View {
        ScrollView {
            VStack(spacing: 0) {
                ZStack {
                    Circle().fill(WovenPalette.primaryFill).frame(width: 64, height: 64)
                    LucideIcon(glyph: .bot, size: 26).foregroundStyle(WovenPalette.primaryForeground)
                }
                .accessibilityHidden(true)
                Text("Your channels")
                    .font(.title3.weight(.semibold))
                    .padding(.top, 18)
                Text("Channels are agents with their own memory and files that you talk with here. Each runs on one of your Macs or Linux machines.")
                    .font(.callout)
                    .foregroundStyle(WovenPalette.mutedForeground)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: 360)
                    .padding(.top, 8)
                if canCreate {
                    Button("New channel", action: onNew)
                        .buttonStyle(WovenPrimaryButtonStyle())
                        .padding(.top, 22)
                        .accessibilityIdentifier("bots-new")
                } else if !model.app.machines.isConnected {
                    Button("Connect a device") { model.openConnect() }
                        .buttonStyle(WovenPrimaryButtonStyle())
                        .padding(.top, 22)
                        .accessibilityIdentifier("bots-connect-mac")
                }
            }
            .padding(.horizontal, 28)
            .padding(.vertical, 48)
            .frame(maxWidth: .infinity)
        }
        .defaultScrollAnchor(.center)
        .accessibilityIdentifier("bots-empty-state")
    }
}
