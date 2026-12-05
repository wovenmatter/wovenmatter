import SwiftUI
import WovenProtocol

/// Every app in the library, pinned first, then most recently changed, in the
/// workspace rail. An app opens beside the chats, where an agent can build and
/// change it.
struct SidebarAppsPage: View {
    let side: SidebarSide
    let apps: [WorkspaceNoteRecord]
    let selectedNoteID: String?
    let onCollapse: () -> Void
    let onBack: (() -> Void)?
    let onMove: (() -> Void)?
    let actions: SidebarActions
    @State private var query = ""
    @State private var pinnedOpen = true
    @State private var appsOpen = true
    @State private var scrollHoverCoordinator = ScrollHoverCoordinator()

    private var matching: [WorkspaceNoteRecord] {
        let words = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return words.isEmpty ? apps : apps.filter { $0.displayTitle.localizedCaseInsensitiveContains(words) }
    }

    var body: some View {
        let matching = self.matching
        let pinned = matching.filter(\.isPinned)
        let unpinned = matching.filter { !$0.isPinned }
        VStack(spacing: 0) {
            SidebarPageHeader(side: side, onCollapse: onCollapse, onBack: onBack, onMove: onMove) {
                SidebarPageTitle(title: "Apps", subtitle: apps.count == 1 ? "1 app" : "\(apps.count) apps")
            } accessory: {
                RailHeaderNewButton(help: "New app", action: actions.onCreateApp)
            }
            HStack(spacing: 8) {
                WovenSearchField(text: $query, prompt: "Search apps")
                if onBack != nil {
                    RailHeaderNewButton(help: "New app", inSearchRow: true, action: actions.onCreateApp)
                }
            }
            .padding(.horizontal, 12)
            .padding(.bottom, 10)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    if !pinned.isEmpty {
                        ListSectionHeader(title: "Pinned", expanded: pinnedOpen) { pinnedOpen.toggle() }
                        if pinnedOpen {
                            ForEach(pinned) { app in row(app) }
                        }
                        ListSectionHeader(title: "Apps", expanded: appsOpen) { appsOpen.toggle() }
                    }
                    if pinned.isEmpty || appsOpen {
                        if unpinned.isEmpty {
                            EmptyListRow(text: query.isEmpty ? "No apps" : "No apps match")
                        } else {
                            ForEach(unpinned) { app in row(app) }
                        }
                    }
                }
                .padding(.horizontal, 8)
                .padding(.bottom, 24)
            }
            .scrollIndicators(.never)
            .environment(\.scrollHoverCoordinator, scrollHoverCoordinator)
            .onScrollPhaseChange { _, phase in
                scrollHoverCoordinator.setScrolling(phase.isScrolling)
            }
        }
    }

    private func row(_ app: WorkspaceNoteRecord) -> some View {
        NoteRow(
            presentation: NoteRowPresentation(
                note: app, kind: app.kind, title: app.displayTitle,
                preview: app.updatedAt.map { "Updated \($0.formatted(.relative(presentation: .named)))" } ?? ""
            ),
            selected: selectedNoteID == app.id,
            folders: [],
            onNoteAction: actions.onNoteAction
        ) {
            actions.onSelectNote(app.id)
        }
    }
}

/// An App with no code yet. It is built from the chat beside it, like any
/// other edit: the open App is shared with whichever agent the chat uses.
struct AppBuildPrompt: View {
    var body: some View {
        VStack(spacing: 10) {
            Text("Ask an agent to build this").font(.system(size: 17, weight: .semibold))
            Text("Describe the app in the chat. The agent you have open builds it here and can connect it to live data.")
                .font(.system(size: 12.5)).foregroundStyle(WovenPalette.mutedForeground)
                .multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: 420)
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
