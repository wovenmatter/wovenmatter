import SwiftUI

/// The person's machines, as this device's core reaches them. With none
/// remembered it is the connect screen.
struct DevicesPage: View {
    @Bindable var model: MobileModel
    @Bindable var connector: MachineConnector
    @State private var confirmsDisconnect = false
    @State private var disconnecting = false

    private var machines: MachinesStore { model.app.machines }

    var body: some View {
        List {
            if machines.isConnected {
                Section {
                    ForEach(machines.connectedMachines) { machine in
                        MachineRow(machine: machine, identityChanged:
                            model.app.machineConnections?.remotes[machine.id]?.identityChanged == true)
                    }
                } header: {
                    SettingsHeader(title: "Your devices", detail: "The Mac and Linux machines your chats run on.")
                }
                Section {
                    SettingsLinkRow(title: "Connect another device", page: .connect)
                        .accessibilityIdentifier("devices-new-code")
                    SettingsActionRow(title: "Disconnect", destructive: true) { confirmsDisconnect = true }
                        .disabled(disconnecting)
                        .accessibilityIdentifier("devices-disconnect")
                }
            } else {
                ConnectSection(model: model, connector: connector)
            }
        }
        .settingsPage("Devices")
        .confirmationDialog("Disconnect this \(ThisDevice.kind)?", isPresented: $confirmsDisconnect, titleVisibility: .visible) {
            Button("Disconnect", role: .destructive) { disconnect() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This \(ThisDevice.kind) forgets your devices and stops syncing. Its chats, notes and apps stay on it.")
        }
    }

    private func disconnect() {
        disconnecting = true
        connector.cancel()
        Task {
            await model.device.disconnect()
            model.app.machineConnections?.removeRemotes()
            await machines.reload()
            disconnecting = false
        }
    }
}

/// Connect to another machine without forgetting known ones.
struct ConnectPage: View {
    @Bindable var model: MobileModel
    @Bindable var connector: MachineConnector
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        List {
            ConnectSection(model: model, connector: connector) { dismiss() }
        }
        .settingsPage("Connect")
    }
}

private struct MachineRow: View {
    let machine: Machine
    let identityChanged: Bool
    @ScaledMetric(relativeTo: .body) private var iconSize: CGFloat = 20

    /// Online, but its library has another shape than this device's.
    private var cannotSync: Bool { machine.isOnline && !machine.syncs }

    var body: some View {
        HStack(spacing: 12) {
            LucideIcon(glyph: machine.platform == .linux ? .container : .monitor, size: iconSize)
                .frame(width: iconSize + 4)
            SettingsRowLayout(title: machine.name, detail: identityChanged
                ? "Another computer answered at this address. Use Connect another device with its new link."
                : cannotSync
                ? "It runs another release, with a different library. Update the one that's behind and they sync again."
                : machine.platform.displayName) {
                if identityChanged {
                    SettingsStatusLabel(text: "Check address", tone: .warning)
                } else if cannotSync {
                    SettingsStatusLabel(text: "Can't sync right now", tone: .warning)
                } else if machine.isOnline {
                    SettingsStatusLabel(text: "Connected", tone: .good)
                } else {
                    SettingsStatusLabel(text: machine.connection.displayName)
                }
            }
        }
        .frame(minHeight: 44)
        .settingsRow()
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("machine-\(machine.id)")
    }
}

extension MachinesStore {
    /// The machines this device is connected to, online or offline: those its
    /// core remembers an address for. After Disconnect the library may still
    /// hold their rows, but they are no longer the device's machines.
    var connectedMachines: [Machine] {
        machines.filter { address(of: $0.id) != nil }
    }

    /// The device remembers where at least one machine is.
    var isConnected: Bool { !connectedMachines.isEmpty }

    /// An online machine's library has another shape than this device's, so
    /// the two do not sync until the one behind is updated.
    var cannotSync: Bool { connectedMachines.contains { $0.isOnline && !$0.syncs } }
}
