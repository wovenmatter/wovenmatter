import SwiftUI
import WovenProtocol

/// A project's devices, as the Mac's Devices… lists them: each with its
/// folder, the default one marked, and Make default, Change folder… and Unlink
/// behind its menu; then Add device….
struct ProjectDevicesSheet: View {
    let model: MobileModel
    let projectID: String
    @Environment(\.dismiss) private var dismiss
    @Environment(\.wovenTheme) private var theme
    @State private var purpose: NewProjectSheet.Purpose?
    @State private var error: String?

    private var workspace: WorkspaceStore { model.app.workspace }
    private var places: HomePlaces { HomePlaces(model: model) }
    private var project: ProjectRecord? { workspace.project(id: projectID) }

    var body: some View {
        NavigationStack {
            List {
                if let project {
                    ForEach(project.machineIDs, id: \.self) { device($0, in: project) }
                    let others = places.reachableDeviceIDs.filter { !project.machineIDs.contains($0) }
                    if !others.isEmpty {
                        Button { purpose = .addDevice(project) } label: {
                            HomeRowLabel(title: "Add device…") { HomeGlyph(glyph: .plus) }
                        }
                        .buttonStyle(HomeRowButtonStyle())
                        .accessibilityIdentifier("project-add-device")
                        .homeRow()
                    }
                }
            }
            .homeList()
            .mobilePageSurface()
            .navigationTitle("Devices")
            .navigationSubtitle(project?.name ?? "")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
        }
        .presentationDetents([.medium, .large])
        .sheet(item: $purpose) { NewProjectSheet(model: model, purpose: $0).sheetTheme(theme) }
        .alert(error ?? "", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
            Button("OK", role: .cancel) {}
        }
        .onChange(of: project == nil) { _, gone in if gone { dismiss() } }
    }

    private func device(_ machineID: String, in project: ProjectRecord) -> some View {
        let isDefault = project.machineIDs.count > 1 && project.defaultMachine == machineID
        let folder = project.current(on: machineID)
        return Menu {
            if project.machineIDs.count > 1 {
                Button("Make default") { change { await $0.updateProject(id: project.id, defaultMachineID: machineID) } }
                    .disabled(isDefault)
            }
            // This device's directories are its own, so there is none to choose.
            if !places.isDevice(machineID), places.isReachable(machineID) {
                Button("Change folder…") { purpose = .changeFolder(project, machineID: machineID) }
            }
            if project.machineIDs.count > 1 {
                Divider()
                Button("Unlink", role: .destructive) { change { await $0.unlinkDevice(machineID, from: project.id) } }
            }
        } label: {
            HomeRowLabel(title: places.title(of: machineID),
                         // This device's own directory is inside the app, so only a machine's is shown.
                         subtitle: places.isDevice(machineID) ? nil : folder?.rootPath) {
                HomeGlyph(glyph: places.isDevice(machineID) ? .smartphone : .monitor)
            } trailing: {
                Text(isDefault ? "Default" : places.isReachable(machineID) ? "" : "Offline")
                    .font(.caption)
                    .foregroundStyle(WovenPalette.mutedForeground)
            }
        }
        .buttonStyle(HomeRowButtonStyle())
        .accessibilityIdentifier("project-device-\(machineID)")
        .homeRow()
    }

    private func change(_ change: @escaping (WorkspaceStore) async -> Bool) {
        Task {
            guard await !change(workspace) else { return }
            error = workspace.projectMutationError ?? "The project could not be changed."
            workspace.clearProjectMutationError()
        }
    }
}
