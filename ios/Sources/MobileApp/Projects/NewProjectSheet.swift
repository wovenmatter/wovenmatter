import SwiftUI
import WovenProtocol

/// A new project, or another device's folder in one. It asks for the device
/// first. On this device a name is enough: the core gives it a directory of its
/// own. On a machine it is a new blank directory there, or one of its existing
/// directories, browsed through its own server as the Mac does.
struct NewProjectSheet: View {
    enum Purpose: Identifiable, Hashable {
        case newProject
        /// Another device's folder in a project.
        case addDevice(ProjectRecord)
        /// Another directory for a project on a device it is already on.
        case changeFolder(ProjectRecord, machineID: String)

        var id: Self { self }

        var project: ProjectRecord? {
            switch self {
            case .newProject: nil
            case .addDevice(let project), .changeFolder(let project, _): project
            }
        }
    }

    let model: MobileModel
    let purpose: Purpose
    @Environment(\.dismiss) private var dismiss
    /// The device that will hold the folder.
    @State private var machineID = ""
    @State private var name = ""
    @State private var linksExisting = false
    @State private var listing: MachineDirectoryListing?
    @State private var chosen: String?
    @State private var filter = ""
    @State private var path = ""
    @State private var browsing = false
    @State private var error: String?
    @State private var creating = false
    @FocusState private var nameFocused: Bool

    private var workspace: WorkspaceStore { model.app.workspace }
    private var places: HomePlaces { HomePlaces(model: model) }

    /// The devices it can be on: those online, without the ones the project is already on.
    private var deviceIDs: [String] {
        switch purpose {
        case .newProject: places.reachableDeviceIDs
        case .addDevice(let project): places.reachableDeviceIDs.filter { !project.machineIDs.contains($0) }
        case .changeFolder(_, let machineID): [machineID]
        }
    }

    private var isOwnDevice: Bool { places.isDevice(machineID) }

    private var trimmedName: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }

    private var canCreate: Bool {
        guard !creating, !machineID.isEmpty, !trimmedName.isEmpty else { return false }
        return linksExisting ? chosen != nil : !trimmedName.contains("/") && trimmedName != "." && trimmedName != ".."
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    if deviceIDs.count > 1 {
                        Picker("Device", selection: $machineID) {
                            ForEach(deviceIDs, id: \.self) { Text(places.title(of: $0)).tag($0) }
                        }
                        .pickerStyle(.menu)
                        .tint(WovenPalette.foreground)
                        .accessibilityIdentifier("home-new-project-device")
                    } else if purpose != .newProject {
                        Text(places.title(of: machineID)).font(.subheadline).foregroundStyle(WovenPalette.mutedForeground)
                    }
                    if !isOwnDevice {
                        WovenSegmentedSelector(options: [false, true], selection: $linksExisting) {
                            $0 ? "Link Existing" : "Create New"
                        }
                        .accessibilityIdentifier("home-new-project-mode")
                    }
                    TextField(purpose == .newProject ? "Project name" : "Folder name", text: $name)
                        .wovenInput()
                        .focused($nameFocused)
                        .submitLabel(.done)
                        .onSubmit { if canCreate { create() } }
                        .accessibilityIdentifier("home-new-project-name")
                    if linksExisting { browser }
                    if let error {
                        Text(error).font(.caption).foregroundStyle(WovenPalette.danger)
                            .accessibilityIdentifier("home-new-project-error")
                    }
                }
                .padding(16)
            }
            .scrollIndicators(.never)
            .mobilePageSurface()
            .navigationTitle(title)
            .navigationSubtitle(purpose.project?.name ?? "")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button(linksExisting ? "Link" : "Create", action: create)
                        .disabled(!canCreate)
                        .accessibilityIdentifier("home-new-project-create")
                }
            }
        }
        .presentationDetents(linksExisting ? [.large] : [.medium, .large])
        .interactiveDismissDisabled(creating)
        .task {
            if machineID.isEmpty { machineID = deviceIDs.first ?? "" }
            if let project = purpose.project { name = project.name } else { nameFocused = true }
        }
        .onChange(of: machineID) { _, _ in
            listing = nil
            chosen = nil
            path = ""
            if isOwnDevice { linksExisting = false }
        }
        .task(id: "\(linksExisting) \(machineID)") {
            if linksExisting, listing == nil { await browse(nil) }
        }
    }

    private var title: String {
        switch purpose {
        case .newProject: "New Project"
        case .addDevice: "Add Device"
        case .changeFolder: "Change Folder"
        }
    }

    /// The machine's directories, one level at a time, from its home directory.
    private var browser: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let listing {
                HStack(spacing: 8) {
                    Button { Task { await browse(listing.parent) } } label: {
                        LucideIcon(glyph: .arrowLeft, size: 16).frame(width: 44, height: 44)
                    }
                    .buttonStyle(WovenIconButtonStyle())
                    .disabled(listing.parent == nil || browsing)
                    .accessibilityLabel("Up one directory")
                    // The directory shown; typing a full path goes there, as on the Mac.
                    TextField("Directory", text: $path)
                        .font(.caption.monospaced())
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .submitLabel(.go)
                        .onSubmit { Task { await browse(path) } }
                        .wovenInput()
                        .accessibilityIdentifier("home-new-project-path")
                    if browsing { ProgressView().controlSize(.small) }
                }
                Button {
                    chosen = listing.path
                    if trimmedName.isEmpty { name = (listing.path as NSString).lastPathComponent }
                } label: {
                    HomeRowLabel(title: chosen == listing.path ? "Using this directory" : "Use this directory") {
                        HomeGlyph(glyph: chosen == listing.path ? .check : .folderOpen)
                    }
                }
                .buttonStyle(HomeRowButtonStyle())
                .disabled(browsing)
                .accessibilityIdentifier("home-new-project-use")
                if listing.directories.count > 8 {
                    WovenSearchField(text: $filter, prompt: "Find a directory here")
                        .textInputAutocapitalization(.never)
                }
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(listing.directories.filter { filter.isEmpty || $0.name.localizedCaseInsensitiveContains(filter) }) { directory in
                        Button { Task { await browse(directory.path) } } label: {
                            HomeRowLabel(title: directory.name) { HomeGlyph(glyph: .folder) }
                        }
                        .buttonStyle(HomeRowButtonStyle())
                        .disabled(browsing)
                    }
                }
            } else if browsing {
                ProgressView().frame(maxWidth: .infinity, minHeight: 88)
            }
            if let chosen {
                Text("Selected: \(chosen)").font(.caption).foregroundStyle(WovenPalette.mutedForeground)
                    .textSelection(.enabled)
            }
        }
    }

    private func browse(_ path: String?) async {
        let machineID = machineID
        browsing = true
        defer { browsing = false }
        do {
            let listing = try await workspace.directories(on: machineID, path: path)
            guard machineID == self.machineID else { return }
            self.listing = listing
            self.path = listing.path
            filter = ""
            error = nil
        } catch is CancellationError {
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func create() {
        guard canCreate else { return }
        creating = true
        let root = linksExisting ? chosen.map { URL(fileURLWithPath: $0, isDirectory: true) } : nil
        Task {
            defer { creating = false }
            if await workspace.createFolder(name: trimmedName, machineID: machineID, externalRoot: root,
                                            projectID: purpose.project?.id) != nil {
                dismiss()
            } else {
                error = workspace.projectMutationError
                    ?? (purpose == .newProject ? "The project could not be made." : "The folder could not be made.")
                workspace.clearProjectMutationError()
            }
        }
    }
}
