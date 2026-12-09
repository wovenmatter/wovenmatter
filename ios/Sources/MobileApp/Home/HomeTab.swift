import SwiftUI
import WovenProtocol

/// Home, where the app opens and you find your way around, as the Mac's
/// sidebar is: New Chat and New Artifact, Scheduled Tasks, Library,
/// Databases, Usage and Settings; then Projects, with All projects, New
/// project, every project (pinned first) and Trash, all at one level; then
/// Recents across everything.
struct HomeTab: View {
    @Bindable var model: MobileModel
    @Environment(\.wovenTheme) private var theme
    @State private var actions = HomeItemActions()
    @State private var makingProject = false
    /// Headings folded away, kept between launches.
    @AppStorage("wovenmatter.mobile.home.collapsed") private var collapsedRaw = ""

    private var app: ApplicationModel { model.app }
    private var places: HomePlaces { HomePlaces(model: model) }
    private var menus: HomeMenus { HomeMenus(model: model, actions: actions) }

    var body: some View {
        VStack(spacing: 0) {
            TabRootHeader(title: "Woven Matter")
            List {
                topRows
                projectsSection
                recents
            }
            .homeList()
            .refreshable { await app.workspace.refresh() }
        }
        .sheet(isPresented: $makingProject) {
            NewProjectSheet(model: model, purpose: .newProject).sheetTheme(theme)
        }
        .homeItemPrompts(actions, model: model)
    }

    // MARK: Top

    @ViewBuilder private var topRows: some View {
        Menu {
            NewChatMenuItems(model: model)
        } label: {
            HomeRowLabel(title: "New Chat") { HomeGlyph(glyph: .squarePen) }
        }
        .buttonStyle(HomeRowButtonStyle())
        .accessibilityIdentifier("home-new-chat")
        .homeRow()
        Menu {
            NewArtifactMenuItems { actions.createArtifact($0, projectID: nil, model: model) }
        } label: {
            HomeRowLabel(title: "New Artifact") { HomeGlyph(glyph: .fileText) }
        }
        .buttonStyle(HomeRowButtonStyle())
        .accessibilityIdentifier("home-new-artifact")
        .homeRow()
        row(glyph: .calendarClock, title: "Scheduled Tasks", identifier: "home-scheduled-tasks") { model.push(.scheduledTasks) }
        row(glyph: .libraryBig, title: "Library", identifier: "home-library") { model.push(.library) }
        row(glyph: .database, title: "Databases", identifier: "home-databases") { model.push(.databases) }
        row(glyph: .barChart, title: "Usage", identifier: "home-usage") { model.push(.usage) }
        row(glyph: .settings, title: "Settings", identifier: "home-settings") { model.openSettings() }
    }

    // MARK: Projects

    @ViewBuilder private var projectsSection: some View {
        let key = "projects"
        HomeHeading(title: "Projects", expanded: isExpanded(key)) { toggle(key) }
            .homeRow()
            .padding(.top, 8)
            .accessibilityIdentifier("home-projects-heading")
        if isExpanded(key) {
            row(glyph: .folderOpen, title: "All projects", identifier: "home-all-projects") { model.push(.allProjects) }
            row(glyph: .plus, title: "New project", identifier: "home-new-project") { makingProject = true }
            let counts = places.counts
            ForEach(places.projects) { project in
                let count = counts[project.id] ?? 0
                Button { model.push(.project(project.id)) } label: {
                    HomeRowLabel(title: project.name) { HomeGlyph(glyph: .folder) } trailing: {
                        HStack(spacing: 6) {
                            if project.isPinned { LucideIcon(glyph: .pin, size: 12) }
                            Text("\(count)").monospacedDigit()
                        }
                        .font(.caption)
                        .foregroundStyle(WovenPalette.mutedForeground)
                    }
                }
                .buttonStyle(HomeRowButtonStyle())
                .contextMenu { menus.project(project) }
                .swipeActions(edge: .leading) { menus.projectPin(project) }
                .accessibilityValue(project.isPinned ? "Pinned, \(count) items" : "\(count) items")
                .accessibilityIdentifier("home-project-\(project.id)")
                .homeRow()
            }
            row(glyph: .trash, title: "Trash", identifier: "home-trash") { model.push(.trash) }
            if app.machines.connectedMachines.isEmpty { connectRows }
        }
    }

    // MARK: No machine yet

    @ViewBuilder private var connectRows: some View {
        row(glyph: .monitor, title: "Connect your Mac", identifier: "home-connect-mac") {
            model.openSettings(.connectMachine)
        }
        .padding(.top, 4)
        HomeCaption("Use your Mac’s agents and projects here, with your chats, notes and apps on both.")
            .homeRow()
            .accessibilityIdentifier("home-connect-mac-caption")
    }

    // MARK: Recents

    @ViewBuilder private var recents: some View {
        let key = "recents"
        HomeHeading(title: "Recents", expanded: isExpanded(key)) { toggle(key) }
            .homeRow()
            .padding(.top, 8)
            .accessibilityIdentifier("home-recents")
        if isExpanded(key) {
            let items = places.recents
            if items.isEmpty { HomeCaption("No recent items").homeRow() }
            ForEach(items) { item in
                switch item {
                case .chat(let chat):
                    HomeChatRow(conversation: chat, subtitle: places.place(of: chat)) { model.open(sessionID: chat.id) }
                        .contextMenu { menus.chat(chat) }
                        .swipeActions(edge: .trailing) { menus.chatSwipes(chat) }
                        .swipeActions(edge: .leading) { menus.chatPin(chat) }
                        .homeRow()
                case .artifact(let note):
                    HomeArtifactRow(note: note, subtitle: note.kind.displayName) { model.open(artifactID: note.id) }
                        .contextMenu { menus.artifact(note) }
                        .swipeActions(edge: .trailing) { menus.artifactSwipes(note) }
                        .swipeActions(edge: .leading) { menus.artifactPin(note) }
                        .homeRow()
                }
            }
        }
    }

    // MARK: Parts

    private func row(glyph: LucideGlyph, title: String, identifier: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HomeRowLabel(title: title) { HomeGlyph(glyph: glyph) }
        }
        .buttonStyle(HomeRowButtonStyle())
        .accessibilityIdentifier(identifier)
        .homeRow()
    }

    private var collapsed: Set<String> { Set(collapsedRaw.split(separator: "\n").map(String.init)) }

    private func isExpanded(_ key: String) -> Bool { !collapsed.contains(key) }

    private func toggle(_ key: String) {
        var keys = collapsed
        if keys.contains(key) { keys.remove(key) } else { keys.insert(key) }
        collapsedRaw = keys.sorted().joined(separator: "\n")
    }
}
