import SwiftUI
import WovenProtocol

/// Home, where the app opens and you find your way around, as the Mac's
/// sidebar is: New Chat and New Artifact, Scheduled Tasks, Library,
/// Databases, Usage and Settings; then Folders, with All workspaces, the
/// local workspace (this device, with Quick Chat and its own folders), the
/// remote workspaces (each machine, online or offline, with its agents and
/// folders) and Trash; then Recents across everything.
struct HomeTab: View {
    @Bindable var model: MobileModel
    @Environment(\.wovenTheme) private var theme
    @State private var actions = FolderItemActions()
    @State private var newFolderOwner: FolderOwner?
    /// Headings folded away, kept between launches.
    @AppStorage("wovenmatter.mobile.folders.collapsed") private var collapsedRaw = ""
    @ScaledMetric(relativeTo: .body) private var logo: CGFloat = 22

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

    /// This device: Quick Chat and the device's own folders.
    @ViewBuilder private var localWorkspace: some View {
        let key = "device"
        FolderHeading(title: "Local workspace", detail: FolderPlaces.deviceTitle, level: 2, expanded: isExpanded(key)) { toggle(key) }
            .folderRow(indent: 8)
            .accessibilityIdentifier("folders-device")
        if isExpanded(key) {
            subheading("Agents", key: key + ":agents", indent: 16)
            if isExpanded(key + ":agents") {
                Button { model.newChat(.quickChat) } label: {
                    FolderRowLabel(title: "Quick Chat") { AgentIcon(runtime: .defaultAgent, size: logo) }
                }
                .buttonStyle(FolderRowButtonStyle())
                .accessibilityIdentifier("folders-quick-chat")
                .folderRow(indent: 24)
            }
            if let deviceID = places.deviceID {
                foldersGroup(machineID: deviceID, key: key, indent: 16)
            }
        }
    }

    // MARK: Remote workspaces

    @ViewBuilder private var remoteWorkspaces: some View {
        let key = "remote"
        FolderHeading(title: "Remote workspaces", level: 2, expanded: isExpanded(key)) { toggle(key) }
            .folderRow(indent: 8)
            .accessibilityIdentifier("folders-remote")
        if isExpanded(key) {
            ForEach(app.machines.connectedMachines) { machineSection($0) }
        }
    }

    // MARK: Machines

    @ViewBuilder private func machineSection(_ machine: Machine) -> some View {
        let key = "machine:" + machine.id
        FolderHeading(title: machine.name, detail: machine.isOnline ? nil : "Offline", level: 2, expanded: isExpanded(key)) { toggle(key) }
            .folderRow(indent: 16)
            .accessibilityIdentifier("folders-machine-\(machine.id)")
        if isExpanded(key) {
            let agents = app.workspace.agents(on: machine.id)
            if !agents.isEmpty || machine.isOnline {
                subheading("Agents", key: key + ":agents", indent: 24)
                if isExpanded(key + ":agents") {
                    if agents.isEmpty { FolderCaption("No agents").folderRow(indent: 32) }
                    ForEach(agents) { agent in
                        Button { model.newChat(ChatTarget(runtime: agent.runtimeKind.runtime, machineID: machine.id)) } label: {
                            FolderRowLabel(title: agent.displayName) { AgentIcon(runtime: agent.runtimeKind, size: logo) }
                        }
                        .buttonStyle(FolderRowButtonStyle())
                        .disabled(!machine.isOnline)
                        .accessibilityLabel("New chat with \(agent.displayName) on \(machine.name)")
                        .accessibilityIdentifier("folders-agent-\(agent.id)")
                        .folderRow(indent: 32)
                    }
                }
            }
            foldersGroup(machineID: machine.id, key: key, indent: 24)
        }
    }

    /// A workspace's Folders: New folder first, then its folders, pinned first.
    @ViewBuilder private func foldersGroup(machineID: String, key: String, indent: CGFloat) -> some View {
        subheading("Folders", key: key + ":folders", indent: indent)
        if isExpanded(key + ":folders") {
            if places.isReachable(machineID) {
                row(glyph: .plus, title: "New folder", identifier: "folders-new-folder-\(machineID)", indent: indent + 8) {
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
                .folderRow(indent: indent + 8)
            }
        }
    }

    // MARK: No machine yet

    @ViewBuilder private var connectRows: some View {
        row(glyph: .monitor, title: "Connect your Mac", identifier: "folders-connect-mac", indent: 8) {
            model.openSettings(.connectMachine)
        }
        .padding(.top, 4)
        FolderCaption("Use your Mac’s agents and folders here, with your chats and artifacts on both.")
            .folderRow(indent: 8)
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

    private func subheading(_ title: String, key: String, indent: CGFloat) -> some View {
        FolderHeading(title: title, level: 3, expanded: isExpanded(key)) { toggle(key) }
            .folderRow(indent: indent)
            .accessibilityIdentifier("folders-heading-\(key)")
    }

    private var collapsed: Set<String> { Set(collapsedRaw.split(separator: "\n").map(String.init)) }

    private func isExpanded(_ key: String) -> Bool { !collapsed.contains(key) }

    private func toggle(_ key: String) {
        var keys = collapsed
        if keys.contains(key) { keys.remove(key) } else { keys.insert(key) }
        collapsedRaw = keys.sorted().joined(separator: "\n")
    }
}
