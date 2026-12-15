import SwiftUI
import WovenProtocol

/// Home, where the app opens and you find your way around, as the Mac's
/// sidebar is: the mark and the name with New Chat and New Note; Bots; then
/// Projects, with All projects, New project, every project (pinned first)
/// and Trash, all at one level; then Recents across everything. Settings is
/// the round button at the bottom-left corner, above the bar.
struct HomeTab: View {
    @Bindable var model: MobileModel
    @Environment(\.wovenTheme) private var theme
    @Environment(\.mobileBarInset) private var barInset
    @State private var actions = HomeItemActions()
    @State private var makingProject = false
    /// Headings folded away, kept between launches.
    @AppStorage("wovenmatter.mobile.home.collapsed") private var collapsedRaw = ""

    private var app: ApplicationModel { model.app }
    private var places: HomePlaces { HomePlaces(model: model) }
    private var menus: HomeMenus { HomeMenus(model: model, actions: actions) }

    var body: some View {
        VStack(spacing: 0) {
            TabRootHeader {
                newButton(.squarePen, "New Chat", identifier: "home-new-chat") { NewChatMenuItems(model: model) }
                newButton(.filePenLine, "New Note", identifier: "home-new-note") {
                    NewNoteMenuItems(model: model, actions: actions)
                }
            }
            List {
                row(glyph: .bot, title: "Bots", identifier: "home-bots") { model.push(.bots) }
                projectsSection
                recents
            }
            .homeList()
            .refreshable { await app.workspace.refresh() }
            // Reserve the strip for the last row while letting the list scroll behind it.
            .safeAreaInset(edge: .bottom, spacing: 6) { settingsStrip }
        }
        .sheet(isPresented: $makingProject) {
            NewProjectSheet(model: model, purpose: .newProject).sheetTheme(theme)
        }
        .homeItemPrompts(actions, model: model)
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
                .accessibilityValue((project.isPinned ? "Pinned, " : "") + (count == 1 ? "1 item" : "\(count) items"))
                .accessibilityIdentifier("home-project-\(project.id)")
                .homeRow()
            }
            row(glyph: .trash, title: "Trash", identifier: "home-trash") { model.push(.trash) }
            if app.machines.connectedMachines.isEmpty { connectRows }
        }
    }

    // MARK: No machine yet

    @ViewBuilder private var connectRows: some View {
        row(glyph: .monitor, title: "Connect a device", identifier: "home-connect-mac") {
            model.openConnect()
        }
        .padding(.top, 4)
        HomeCaption("Connect to one Mac or Linux machine to find your other devices on Tailscale.")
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

    private func newButton<Items: View>(_ glyph: LucideGlyph, _ title: String, identifier: String,
                                        @ViewBuilder items: () -> Items) -> some View {
        Menu(content: items) {
            LucideIcon(glyph: glyph, size: 20).frame(width: 44, height: 44).contentShape(Rectangle())
        }
        .accessibilityLabel(title)
        .accessibilityIdentifier(identifier)
    }

    /// Settings at the bottom-left corner, the list fading out behind it.
    private var settingsStrip: some View {
        let page = theme.palette.workspace
        return settingsButton
            .frame(maxWidth: .infinity, alignment: .leading)
            .background {
                LinearGradient(stops: [.init(color: page.opacity(0), location: 0),
                                       .init(color: page.opacity(0.92), location: 0.5),
                                       .init(color: page, location: 1)],
                               startPoint: .top, endPoint: .bottom)
                    .padding(.top, -18)
                    .allowsHitTesting(false)
            }
    }

    private var settingsButton: some View {
        Button { model.openSettings() } label: {
            LucideIcon(glyph: .settings, size: 20)
                .frame(width: 46, height: 46)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(WovenPalette.foreground)
        .background(theme.palette.workspace, in: Circle())
        .overlay { Circle().strokeBorder(theme.palette.border) }
        .shadow(color: .black.opacity(0.08), radius: 10, y: 3)
        .hoverEffect(.highlight)
        .accessibilityLabel("Settings")
        .accessibilityIdentifier("home-settings")
        .padding(.leading, 16)
        // The bar's gradient extends above its content inset.
        .padding(.bottom, 4 + (barInset > 0 ? MobileTabBar.fade : 0))
    }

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
