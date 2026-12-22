import SwiftUI
import WovenProtocol

/// A single item takes the collection's place without selecting a chat or
/// opening an asset tab. Back is available even while a remote file loads.
struct VaultItemPage<AskButton: View>: View {
    let item: VaultItem
    let vault: VaultStore
    let assets: WorkspaceAssetSession
    let back: () -> Void
    @ViewBuilder let askButton: AskButton
    @Environment(\.wovenTheme) private var theme
    @State private var file: URL?
    @State private var page: WMBrowserPage?
    @State private var failure: String?
    @State private var attempt = 0

    private var link: URL? { VaultItem.webURL(item.url) }
    private var title: String {
        if !item.title.isEmpty { return item.title }
        return item.attachment?.name ?? link?.host() ?? item.url
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            content
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background(theme.palette.workspace)
        .task(id: attempt) {
            failure = nil
            do {
                if let attachment = item.attachment {
                    let url = try await vault.file(attachment)
                    try Task.checkCancellation()
                    file = url
                } else if let link {
                    page = try assets.previewVaultLink(link)
                } else {
                    failure = "This link is invalid."
                }
            } catch {
                if !Task.isCancelled { failure = DatabasesStore.message(error) }
            }
        }
        .onChange(of: page?.closed) { _, closed in
            if closed == true, page?.failureReason == nil { back() }
        }
        // Switching surfaces can remove the preview without going through Back.
        .onDisappear { page?.discardPreview() }
    }

    private var header: some View {
        HStack(spacing: 12) {
            Button {
                // Keep the page mounted if the person chooses Stay in a
                // website's unsaved-changes dialog.
                if let page, !page.closed { page.close() } else { back() }
            } label: {
                HStack(spacing: 6) {
                    LucideIcon(glyph: .arrowLeft, size: 16)
                    Text("Vault")
                }
            }
            .buttonStyle(WovenQuietButtonStyle())
            .keyboardShortcut("[", modifiers: .command)
            .accessibilityLabel("Back to Vault").help("Back to Vault")
            .fixedSize()

            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.system(size: 16, weight: .semibold))
                    .lineLimit(1).truncationMode(.middle).help(title)
                if !item.note.isEmpty {
                    Text(item.note).font(.callout).foregroundStyle(WovenPalette.mutedForeground)
                        .lineLimit(2).help(item.note)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            HStack(spacing: 2) {
                if let file {
                    action("Reveal in Finder", .folderOpen) {
                        NSWorkspace.shared.activateFileViewerSelecting([file])
                    }
                    action(DocumentExternalApplication.openTitle(for: file), .externalLink) {
                        NSWorkspace.shared.open(file)
                    }
                } else if let link {
                    action("Open in default browser", .externalLink) { NSWorkspace.shared.open(link) }
                }
                askButton
            }
        }
        .padding(.leading, 28).padding(.trailing, 20)
        .padding(.top, 40).padding(.bottom, 12)
    }

    private func action(_ title: String, _ glyph: LucideGlyph, perform: @escaping () -> Void) -> some View {
        Button(action: perform) {
            LucideIcon(glyph: glyph, size: 16).frame(width: 36, height: 36)
        }
        .buttonStyle(WovenIconButtonStyle()).accessibilityLabel(title).help(title)
    }

    @ViewBuilder private var content: some View {
        if let file {
            DocumentQuickLookView(url: file)
                .accessibilityLabel("Preview of \(file.lastPathComponent)")
        } else if let page {
            let revision = assets.pageRevision
            if page.closed {
                unavailable(page.failureReason ?? "The page closed.")
            } else {
                BrowserPane(page: page, revision: revision, machines: [], move: { _ in },
                            clearSignIns: { assets.clearSignIns() }, signInSync: assets.signInSync)
            }
        } else if let failure {
            unavailable(failure)
        } else {
            ProgressView("Opening…")
        }
    }

    private func unavailable(_ message: String) -> some View {
        ContentUnavailableView {
            Label("Preview unavailable", systemImage: "exclamationmark.circle")
        } description: {
            Text(message)
        } actions: {
            Button("Try again") {
                page = nil
                attempt += 1
            }
            .buttonStyle(WovenQuietButtonStyle())
        }
    }
}
