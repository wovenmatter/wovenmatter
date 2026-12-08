import SwiftUI

/// Lists devices to choose one: online ones can be chosen.
struct DeviceChooser: View {
    let title: String
    let machines: [Machine]
    let name: (Machine) -> String
    let onCancel: () -> Void
    let onChoose: (Machine) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(title).font(.system(size: 14, weight: .semibold))
            VStack(spacing: 2) {
                if machines.isEmpty {
                    Text("No other devices")
                        .font(.system(size: 12))
                        .foregroundStyle(WovenPalette.mutedForeground)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.vertical, 6)
                }
                ForEach(machines) { machine in
                    Button { onChoose(machine) } label: {
                        HStack(spacing: 8) {
                            MachineConnectionIcon(platform: machine.platform, size: 14)
                            Text(name(machine)).lineLimit(1)
                            Spacer(minLength: 8)
                            if !machine.isOnline {
                                Text(machine.connection.displayName)
                                    .font(.system(size: 11.5))
                                    .foregroundStyle(WovenPalette.mutedForeground)
                            }
                        }
                        .padding(.horizontal, 8)
                        .frame(height: WovenMetrics.rowHeight)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(WovenQuietButtonStyle())
                    .disabled(!machine.isOnline)
                }
            }
            HStack {
                Spacer()
                Button("Cancel", action: onCancel).keyboardShortcut(.cancelAction)
            }
        }
        .font(.system(size: 13))
        .foregroundStyle(WovenPalette.foreground)
        .padding(16)
        .frame(width: 300)
    }
}

/// New workspace: choose a device, then make a directory there or link one.
struct NewWorkspacePopover: View {
    let workspace: WorkspaceStore
    let settings: SettingsStore
    let machines: [Machine]
    let onCancel: () -> Void
    let onCreate: (String, String, URL?) -> Void
    @State private var machine: Machine?

    var body: some View {
        if let machine {
            NewFolderPopover(
                workspace: workspace,
                machine: machine,
                workspaceTitle: settings.deviceName(of: machine),
                onCancel: onCancel,
                onCreate: onCreate
            )
        } else {
            DeviceChooser(
                title: "New workspace",
                machines: machines,
                name: settings.deviceName(of:),
                onCancel: onCancel,
                onChoose: { machine = $0 }
            )
        }
    }
}

/// A workspace's devices: each one's folder, which is the default, and linking,
/// changing and unlinking them.
struct WorkspaceDevicesPopover: View {
    let workspace: WorkspaceRecord
    let store: WorkspaceStore
    let settings: SettingsStore
    let machines: [Machine]
    let onClose: () -> Void
    /// A device, and a new directory's name or an existing directory there, to link to the workspace.
    let onLink: (String, String, URL?) -> Void
    let onUnlink: (String) -> Void
    let onMakeDefault: (String) -> Void
    let onSetReferencePaths: (String, [String]) -> Void

    private enum Step: Equatable {
        case list
        case chooseDevice
        case link(String)
        case change(String)
        case references(String)
    }

    @State private var step = Step.list

    var body: some View {
        switch step {
        case .list:
            list
        case .chooseDevice:
            DeviceChooser(
                title: "Add device",
                machines: machines.filter { !workspace.machineIDs.contains($0.id) },
                name: settings.deviceName(of:),
                onCancel: { step = .list },
                onChoose: { step = .link($0.id) }
            )
        case .link(let machineID), .change(let machineID):
            let machine = machines.first { $0.id == machineID }
            NewFolderPopover(
                workspace: store,
                machine: machine,
                workspaceTitle: machine.map(settings.deviceName(of:)) ?? "",
                title: step == .link(machineID) ? "Add device" : "Change folder",
                name: workspace.name,
                namePrompt: "Folder name",
                onCancel: { step = .list },
                onCreate: { name, machineID, root in
                    step = .list
                    onLink(machineID, name, root)
                }
            )
        case .references(let machineID):
            if let member = workspace.current(on: machineID) {
                FolderReferencesPopover(
                    folder: member,
                    isOnThisMac: machines.first { $0.id == machineID }?.isThisMachine == true,
                    onClose: { step = .list },
                    onChange: { onSetReferencePaths(member.id, $0) }
                )
            }
        }
    }

    private var list: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(workspace.name).font(.system(size: 14, weight: .semibold))
            VStack(spacing: 6) {
                ForEach(workspace.machineIDs, id: \.self) { machineID in
                    deviceRow(machineID)
                }
            }
            HStack {
                Button("Add device…") { step = .chooseDevice }
                    .disabled(machines.allSatisfy { workspace.machineIDs.contains($0.id) })
                Spacer()
                Button("Done", action: onClose).keyboardShortcut(.defaultAction)
            }
        }
        .font(.system(size: 13))
        .foregroundStyle(WovenPalette.foreground)
        .padding(16)
        .frame(width: 360)
    }

    private func deviceRow(_ machineID: String) -> some View {
        let machine = machines.first { $0.id == machineID }
        let isDefault = workspace.defaultMachine == machineID
        let multiple = workspace.machineIDs.count > 1
        return HStack(alignment: .top, spacing: 8) {
            MachineConnectionIcon(platform: machine?.platform ?? .mac, size: 14)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(machine.map(settings.deviceName(of:)) ?? "Removed device").lineLimit(1)
                    if isDefault, multiple {
                        Text("Default")
                            .font(.system(size: 11.5))
                            .foregroundStyle(WovenPalette.mutedForeground)
                    }
                    if let machine, !machine.isOnline {
                        Text(machine.connection.displayName)
                            .font(.system(size: 11.5))
                            .foregroundStyle(WovenPalette.mutedForeground)
                    }
                }
                Text(workspace.current(on: machineID)?.rootPath ?? "Not linked")
                    .font(.system(size: 11.5))
                    .foregroundStyle(WovenPalette.mutedForeground)
                    .lineLimit(2)
                    .truncationMode(.middle)
                    .textSelection(.enabled)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            Menu {
                Button("Make default") { onMakeDefault(machineID) }
                    .disabled(isDefault)
                Button("Change folder…") { step = .change(machineID) }
                    .disabled(machine?.isOnline != true)
                Button("Reference locations…") { step = .references(machineID) }
                Divider()
                Button("Unlink", role: .destructive) { onUnlink(machineID) }
                    .disabled(!multiple)
            } label: {
                Image(systemName: "ellipsis")
                    .frame(width: 24, height: 24)
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .help("Device options")
        }
    }
}
