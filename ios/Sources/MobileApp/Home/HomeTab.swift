import SwiftUI
import WovenProtocol

/// Home, where the app opens and you find your way around, as the Mac's
/// sidebar is: New Chat and New Artifact, Scheduled Tasks, Library,
/// Databases, Usage and Settings; then Folders, with All workspaces, the
/// local workspace (this device's folders), the remote workspaces (each
/// machine, online or offline, with its folders) and Trash; then Recents
/// across everything. Each workspace lists New folder and its folders, and
/// no agents.
struct HomeTab: View {
    @Bindable var model: MobileModel
    @Environment(\.wovenTheme) private var theme
    @State private var actions = FolderItemActions()
    @State private var newFolderOwner: FolderOwner?
    /// Headings folded away, kept between launches.
    @AppStorage("wovenmatter.mobile.folders.collapsed") private var collapsedRaw = ""

    private var app: ApplicationModel { model.app }
    private var places: FolderPlaces { FolderPlaces(model: model) }
    private var menus: FolderMenus { FolderMenus(model: model, actions: actions) }

    var body: some View {
        VStack(spacing: 0) {
            TabRootHeader(title: "Woven Matter")
            List {
                topRows
                foldersSection
                recents
            }
            .folderList()
            .refreshable { await app.workspace.refresh() }
        }
        .sheet(item: $newFolderOwner) { owner in
            NewFolderSheet(model: model, owner: owner).sheetTheme(theme)
        }
        .folderItemPrompts(actions, model: model)
    }

    // MARK: Top

    @ViewBuilder private var topRows: some View {
        Menu {
            NewChatMenuItems(model: model)
        } label: {
            FolderRowLabel(title: "New Chat") { FolderGlyph(glyph: .squarePen) }
        }
        .buttonStyle(FolderRowButtonStyle())
        .accessibilityIdentifier("home-new-chat")
        .folderRow()
        Menu {
            NewArtifactMenuItems { actions.createArtifact($0, folderID: nil, model: model) }
        } label: {
            FolderRowLabel(title: "New Artifact") { FolderGlyph(glyph: .fileText) }
        }
        .buttonStyle(FolderRowButtonStyle())
        .accessibilityIdentifier("home-new-artifact")
        .folderRow()
        row(glyph: .calendarClock, title: "Scheduled Tasks", identifier: "home-scheduled-tasks") { model.push(.scheduledTasks) }
        row(glyph: .libraryBig, title: "Library", identifier: "home-library") { model.push(.library) }
        row(glyph: .database, title: "Databases", identifier: "home-databases") { model.push(.databases) }
        row(glyph: .barChart, title: "Usage", identifier: "home-usage") { model.push(.usage) }
        row(glyph: .settings, title: "Settings", identifier: "home-settings") { model.openSettings() }
    }

    // MARK: Folders

    @ViewBuilder private var foldersSection: some View {
        let key = "folders"
        FolderHeading(title: "Folders", expanded: isExpanded(key)) { toggle(key) }
            .folderRow()
            .padding(.top, 8)
            .accessibilityIdentifier("folders-heading")
        if isExpanded(key) {
            row(glyph: .folderOpen, title: "All workspaces", identifier: "folders-all") { model.push(.allWorkspaces) }
            localWorkspace
            if app.machines.connectedMachines.isEmpty {
                connectRows
            } else {
                remoteWorkspaces
            }
            row(glyph: .trash, title: "Trash", identifier: "folders-trash") { model.push(.trash) }
                .padding(.top, 4)
        }
    }

    // MARK: Local workspace

    /// This device's folders.
    @ViewBuilder private var localWorkspace: some View {
        let key = "device"
        FolderHeading(title: "Local workspace", detail: FolderPlaces.deviceTitle, level: 2, expanded: isExpanded(key)) { toggle(key) }
            .folderRow()
            .accessibilityIdentifier("folders-device")
        if isExpanded(key), let deviceID = places.deviceID {
            folders(machineID: deviceID, indent: 8)
        }
    }

    // MARK: Remote workspaces

    @ViewBuilder private var remoteWorkspaces: some View {
        let key = "remote"
        FolderHeading(title: "Remote workspaces", level: 2, expanded: isExpanded(key)) { toggle(key) }
            .folderRow()
            .accessibilityIdentifier("folders-remote")
        if isExpanded(key) {
            ForEach(app.machines.connectedMachines) { machineSection($0) }
        }
    }

    /// A machine's folders, at its heading's level, as on the Mac.
    @ViewBuilder private func machineSection(_ machine: Machine) -> some View {
        let key = "machine:" + machine.id
        FolderHeading(title: machine.name, detail: machine.isOnline ? nil : "Offline", level: 2, expanded: isExpanded(key)) { toggle(key) }
            .folderRow(indent: 8)
            .accessibilityIdentifier("folders-machine-\(machine.id)")
        if isExpanded(key) {
            folders(machineID: machine.id, indent: 8)
        }
    }

    /// A workspace's New folder row, then its folders, pinned first.
    @ViewBuilder private func folders(machineID: String, indent: CGFloat) -> some View {
        if places.isReachable(machineID) {
            row(glyph: .plus, title: "New folder", identifier: "folders-new-folder-\(machineID)", indent: indent) {
                newFolderOwner = places.owner(machineID)
            }
        }
        let counts = places.counts
        ForEach(places.folders(on: machineID)) { folder in
            let count = counts[folder.id].map { $0.chats + $0.artifacts } ?? 0
            Button { model.push(.folder(folder.id)) } label: {
                FolderRowLabel(title: folder.name) { FolderGlyph(glyph: .folder) } trailing: {
                    HStack(spacing: 6) {
                        if folder.isPinned { LucideIcon(glyph: .pin, size: 12) }
                        Text("\(count)").monospacedDigit()
                    }
                    .font(.caption)
                    .foregroundStyle(WovenPalette.mutedForeground)
                }
            }
            .buttonStyle(FolderRowButtonStyle())
            .contextMenu { menus.folder(folder) }
            .swipeActions(edge: .leading) { menus.folderPin(folder) }
            .accessibilityValue(folder.isPinned ? "Pinned, \(count) items" : "\(count) items")
            .accessibilityIdentifier("folders-folder-\(folder.id)")
            .folderRow(indent: indent)
        }
    }

    // MARK: No machine yet

    @ViewBuilder private var connectRows: some View {
        row(glyph: .monitor, title: "Connect your Mac", identifier: "folders-connect-mac") {
            model.openSettings(.connectMachine)
        }
        .padding(.top, 4)
        FolderCaption("Use your Mac’s agents and folders here, with your chats and artifacts on both.")
            .folderRow()
            .accessibilityIdentifier("folders-connect-mac-caption")
    }

    // MARK: Recents

    @ViewBuilder private var recents: some View {
        let key = "recents"
        FolderHeading(title: "Recents", expanded: isExpanded(key)) { toggle(key) }
            .folderRow()
            .padding(.top, 8)
            .accessibilityIdentifier("folders-recents")
        if isExpanded(key) {
            let items = places.recents
            if items.isEmpty { FolderCaption("No recent items").folderRow() }
            ForEach(items) { item in
                switch item {
                case .chat(let chat):
                    FolderChatRow(conversation: chat, subtitle: places.place(of: chat)) { model.open(sessionID: chat.id) }
                        .contextMenu { menus.chat(chat) }
                        .swipeActions(edge: .trailing) { menus.chatSwipes(chat) }
                        .swipeActions(edge: .leading) { menus.chatPin(chat) }
                        .folderRow()
                case .artifact(let note):
                    FolderArtifactRow(note: note, subtitle: note.kind.displayName) { model.open(artifactID: note.id) }
                        .contextMenu { menus.artifact(note) }
                        .swipeActions(edge: .trailing) { menus.artifactSwipes(note) }
                        .swipeActions(edge: .leading) { menus.artifactPin(note) }
                        .folderRow()
                }
            }
        }
    }

    // MARK: Parts

    private func row(glyph: LucideGlyph, title: String, identifier: String, indent: CGFloat = 0,
                     action: @escaping () -> Void) -> some View {
        Button(action: action) {
            FolderRowLabel(title: title) { FolderGlyph(glyph: glyph) }
        }
        .buttonStyle(FolderRowButtonStyle())
        .accessibilityIdentifier(identifier)
        .folderRow(indent: indent)
    }

    private var collapsed: Set<String> { Set(collapsedRaw.split(separator: "\n").map(String.init)) }

    private func isExpanded(_ key: String) -> Bool { !collapsed.contains(key) }

    private func toggle(_ key: String) {
        var keys = collapsed
        if keys.contains(key) { keys.remove(key) } else { keys.insert(key) }
        collapsedRaw = keys.sorted().joined(separator: "\n")
    }
}
