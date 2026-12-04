import SwiftUI
import WovenProtocol

/// Every app in the library, pinned first, then most recently changed. An
/// app opens beside the chats, where an agent can build and change it.
struct AppsView: View {
    @Environment(\.wovenTheme) private var theme
    @Bindable var model: ApplicationModel
    let onOpen: (String) -> Void
    let onCreate: () -> Void
    let onAction: (WorkspaceNoteRecord, NoteMenuAction) -> Void
    @State private var query = ""

    private var apps: [WorkspaceNoteRecord] {
        let all = (model.workspace.workspaceOverview?.notes ?? []).filter { $0.kind == .html }
        let words = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let matching = words.isEmpty ? all : all.filter { $0.displayTitle.localizedCaseInsensitiveContains(words) }
        return matching.filter(\.isPinned) + matching.filter { !$0.isPinned }
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            if apps.isEmpty {
                ContentUnavailableView {
                    Label(query.isEmpty ? "No apps yet" : "No matching apps", systemImage: "app.dashed")
                } description: {
                    Text(query.isEmpty ? "Ask an agent to build one, or start a new app." : "Try other words.")
                } actions: {
                    if query.isEmpty {
                        Button("New app", action: onCreate).buttonStyle(WovenPrimaryButtonStyle())
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(apps) { app in
                            NoteRow(
                                presentation: NoteRowPresentation(
                                    note: app, kind: app.kind, title: app.displayTitle,
                                    preview: app.updatedAt.map { "Updated \($0.formatted(.relative(presentation: .named)))" } ?? ""
                                ),
                                selected: false,
                                folders: [],
                                onNoteAction: onAction
                            ) {
                                onOpen(app.id)
                            }
                        }
                    }
                    .frame(maxWidth: 768, alignment: .leading)
                    .padding(.horizontal, 24)
                    .padding(.bottom, 24)
                }
                .scrollIndicators(.never)
            }
        }
        .background(theme.palette.workspace)
        .formFocusDismissal {}
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 12) {
                LucideIcon(glyph: .appWindow, size: 18)
                    .foregroundStyle(WovenPalette.primary)
                    .frame(width: 36, height: 36)
                    .background(WovenPalette.muted)
                    .clipShape(RoundedRectangle(cornerRadius: WovenMetrics.controlRadius, style: .continuous))
                Text("Apps")
                    .font(.system(size: 22, weight: .semibold))
                    .tracking(-0.3)
                Spacer(minLength: 16)
                Button(action: onCreate) {
                    Label("New app", systemImage: "plus")
                }
                .buttonStyle(WovenPrimaryButtonStyle())
            }
            WovenSearchField(text: $query, prompt: "Search apps")
                .frame(maxWidth: 768)
        }
        .padding(.horizontal, 32)
        .padding(.top, 56)
        .padding(.bottom, 18)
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
