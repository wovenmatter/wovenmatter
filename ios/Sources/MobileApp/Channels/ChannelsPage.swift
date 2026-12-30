import SwiftUI

/// The Channels page, opened from Home: New channel and your channels, each
/// followed on the machine it runs on through the shared `ChannelsStore`. A row
/// opens that channel's main chat and a chevron shows its threads; a main chat
/// or thread opens as its own page. On iPad the list sits beside the open chat.
struct ChannelsPage: View {
    @Bindable var model: MobileModel
    @Environment(\.horizontalSizeClass) private var sizeClass
    @Environment(\.wovenTheme) private var theme
    @State private var choosingMachine = false
    @State private var naming = false
    @State private var newName = ""
    @State private var newMachineID = ""
    /// On iPad, the chat beside the list; the first channel's until another is chosen.
    @State private var selection: ChannelTarget?
    /// The chat last beside the list, until its page finds the channel deleted.
    @State private var last: ChannelTarget?
    @State private var actions = HomeItemActions()

    private var channels: ChannelsStore { model.app.channels }
    /// Machines a new channel can start on. A device runs none.
    private var newChannelMachines: [Machine] { channels.machineChoices.filter(\.isOnline) }

    var body: some View {
        Group {
            if channels.hasChannels {
                if sizeClass == .regular {
                    HStack(spacing: 0) {
                        list.frame(width: 340)
                        Rectangle().fill(theme.palette.border).frame(width: 0.5).ignoresSafeArea(edges: .bottom)
                        if let shown {
                            ChannelPage(model: model, target: shown, embedded: true) { (selection, last) = (nil, nil) }
                                // Not its machine: a channel that moves keeps its page, and a prompt open on it.
                                .id([shown.channelID, shown.conversationID.map(String.init)])
                                .frame(maxWidth: .infinity)
                        } else {
                            Spacer().frame(maxWidth: .infinity)
                        }
                    }
                } else {
                    list
                }
            } else {
                ChannelsEmptyState(model: model, canCreate: !newChannelMachines.isEmpty, onNew: startNew)
            }
        }
        .navigationTitle("Channels")
        .navigationSubtitle(subtitle)
        .navigationBarTitleDisplayMode(.inline)
        .confirmationDialog("Runs on", isPresented: $choosingMachine, titleVisibility: .visible) {
            ForEach(newChannelMachines) { machine in
                Button(machine.name) { name(on: machine.id) }
            }
        }
        .alert("New channel", isPresented: $naming) {
            TextField("Channel name", text: $newName)
            Button("Cancel", role: .cancel) {}
            Button("Create") { create() }
                .disabled(newName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
        .homeItemPrompts(actions, model: model)
        .onChange(of: shown, initial: true) { _, shown in last = shown }
    }

    private var list: some View {
        ChannelsList(channels: channels, menus: HomeMenus(model: model, actions: actions), selected: sizeClass == .regular ? shown : nil,
                 canCreate: !newChannelMachines.isEmpty, onNew: startNew, onOpen: open)
    }

    /// On iPad, the chat beside the list. One whose channel no machine lists stays until its page has found
    /// it deleted: as it moves, neither machine may list it for a moment.
    private var shown: ChannelTarget? {
        if let chosen = selection ?? last, selection != nil || !channels.channels.contains(where: { $0.id == chosen.channelID }) {
            // A deleted thread gives way to its channel's main chat.
            return channels.isDeleted(chosen) ? ChannelTarget(machineID: chosen.machineID, channelID: chosen.channelID) : chosen
        }
        return channels.channels.first.map { ChannelTarget(machineID: $0.machineID, channelID: $0.id) }
    }

    /// How many channels there are, as the Mac's page says it.
    private var subtitle: String {
        // Until the channels load, a count of none would be wrong.
        let count = channels.channels.count
        guard count > 0 || channels.hasLoadedChannels else { return "" }
        return "\(count) \(count == 1 ? "channel" : "channels")"
    }

    /// Shows a chat: beside the list on iPad, as its own page on iPhone.
    private func open(_ target: ChannelTarget) {
        if sizeClass == .regular {
            selection = target
        } else {
            model.open(channel: target)
        }
    }

    /// New channel asks where it runs when more than one machine could run it.
    private func startNew() {
        if newChannelMachines.count > 1 {
            choosingMachine = true
        } else if let machine = newChannelMachines.first {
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
        let first = channels.hasLoadedChannels && !channels.hasChannels
        Task {
            let channel = await channels.createChannel(name: name, on: machineID, first: first) {
                channels.notice = "“\(name)” wasn’t created. \($0)"
            }
            if let channel { open(ChannelTarget(machineID: machineID, channelID: channel.id)) }
        }
    }
}

/// Before there are any channels: what they are, and New channel once a
/// machine that can run one is connected; with none, the way to connect one.
private struct ChannelsEmptyState: View {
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
                        .accessibilityIdentifier("channels-new")
                } else if !model.app.machines.isConnected {
                    Button("Connect a device") { model.openConnect() }
                        .buttonStyle(WovenPrimaryButtonStyle())
                        .padding(.top, 22)
                        .accessibilityIdentifier("channels-connect-mac")
                }
            }
            .padding(.horizontal, 28)
            .padding(.vertical, 48)
            .frame(maxWidth: .infinity)
        }
        .defaultScrollAnchor(.center)
        .accessibilityIdentifier("channels-empty-state")
    }
}
