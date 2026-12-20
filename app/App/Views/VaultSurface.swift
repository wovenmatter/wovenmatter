import SwiftUI
import WovenProtocol

/// The same link collection, search and actions in both apps.
struct VaultSurface: View {
    let vault: VaultStore
    let ask: (String) -> Void
    @Environment(\.wovenTheme) private var theme
    @State private var address = ""
    @State private var query = ""
    @State private var page = 0
    @State private var result: SearchVault.Reply?
    @State private var loadError: String?
    @State private var saved: UUID?
    @State private var error: String?
    @State private var editing: VaultItem?
    @State private var removing: VaultItem?
    @State private var saving = false
    @FocusState private var enteringLink: Bool

    private struct LoadKey: Equatable {
        let query: String
        let page: Int
        let revision: Int
    }

    private var loadKey: LoadKey { LoadKey(query: query, page: page, revision: vault.revision) }

    var body: some View {
        VStack(spacing: 0) {
            #if os(macOS)
            HStack(spacing: 10) {
                LucideIcon(glyph: .container, size: 18)
                    .foregroundStyle(WovenPalette.primary).frame(width: 36, height: 36)
                    .background(WovenPalette.muted).clipShape(DesktopShapes.card)
                Text("Vault").font(.system(size: 22, weight: .semibold)).tracking(-0.3)
                Spacer()
            }
            .padding(.top, 44).padding(.bottom, 16)
            #endif
            capture
            WovenSearchField(text: $query, prompt: "Search Vault")
                .padding(.vertical, 12)
            if let failure = vault.importError {
                HStack {
                    Text("A share is waiting. \(failure)").foregroundStyle(WovenPalette.danger)
                    Button("Retry") { vault.importShares() }.buttonStyle(WovenQuietButtonStyle())
                }
            }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    if let loadError {
                        Text(loadError).foregroundStyle(WovenPalette.danger)
                        Button("Try again") { vault.revision += 1 }.buttonStyle(WovenQuietButtonStyle())
                    } else if let result {
                        if result.items.isEmpty { empty }
                        ForEach(result.items) { item in
                            row(item)
                            Divider()
                        }
                        if page > 0 || result.more { pager(result.more) }
                    } else {
                        ProgressView().frame(maxWidth: .infinity).padding(.top, 48)
                    }
                }
                .padding(.bottom, 24)
            }
            .scrollIndicators(.never)
            .scrollDismissesKeyboard(.interactively)
            .id(page)
            .id(saved)
        }
        #if os(macOS)
        .padding(.horizontal, 32)
        .background(theme.palette.workspace)
        #else
        .padding(.horizontal, 18).padding(.top, 10)
        .frame(maxWidth: 760).frame(maxWidth: .infinity)
        .navigationTitle("Vault").navigationBarTitleDisplayMode(.inline)
        #endif
        .dropDestination(for: URL.self, isEnabled: !saving) { links, _ in
            guard links.count == 1, let link = links.first, VaultItem.webURL(link.absoluteString) != nil else {
                error = "Drop one web link at a time."
                return
            }
            save(SaveToVault(url: link.absoluteString))
        }
        .task(id: loadKey) {
            do {
                try await Task.sleep(for: .milliseconds(150))
                let response = try await vault.call(SearchVault(query: query, offset: page * 25))
                guard !Task.isCancelled else { return }
                loadError = nil
                if response.items.isEmpty, page > 0 { page -= 1 } else { result = response }
            } catch {
                if !Task.isCancelled { loadError = DatabasesStore.message(error) }
            }
        }
        .onChange(of: query) { page = 0 }
        .onAppear { vault.importShares() }
        .alert("Vault", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
            Button("OK") { error = nil }
        } message: { Text(error ?? "") }
        .confirmationDialog("Remove this link from Vault on all devices?", isPresented: Binding(
            get: { removing != nil }, set: { if !$0 { removing = nil } }
        ), titleVisibility: .visible, presenting: removing) { item in
            Button("Remove from Vault", role: .destructive) {
                Task {
                    do { _ = try await vault.call(DeleteVaultItem(id: item.id)) }
                    catch { self.error = DatabasesStore.message(error) }
                }
            }
        } message: { item in Text(item.url) }
        .sheet(item: $editing) { item in
            VaultEditor(item: item, vault: vault)
                .environment(\.wovenTheme, theme)
                .preferredColorScheme(theme.colorScheme)
        }
    }

    private var capture: some View {
        HStack(spacing: 8) {
            TextField("Paste a link", text: $address)
                .wovenInput()
                .focused($enteringLink)
                .autocorrectionDisabled()
                #if os(iOS)
                .keyboardType(.URL).textInputAutocapitalization(.never).submitLabel(.done)
                #endif
                .onSubmit(saveAddress)
                .accessibilityIdentifier("vault-address")
            Button("Save", action: saveAddress)
                .buttonStyle(WovenPrimaryButtonStyle())
                .disabled(saving || address.isEmpty)
                .accessibilityIdentifier("vault-save")
        }
    }

    private func saveAddress() {
        guard !saving else { return }
        guard let link = VaultInbox.capture(text: address) else {
            error = "Enter an http or https link."
            return
        }
        save(link, clearing: address)
    }

    private func save(_ link: SaveToVault, clearing input: String? = nil) {
        saving = true
        Task {
            defer { saving = false }
            do {
                _ = try await vault.call(link)
                if input == address { address = ""; enteringLink = false }
                query = ""
                page = 0
                saved = link.id
            } catch {
                self.error = DatabasesStore.message(error)
            }
        }
    }

    private var empty: some View {
        VStack(spacing: 8) {
            Text(query.isEmpty ? "Save a link for later" : "No links match").font(.headline)
            Text(query.isEmpty
                 ? "Paste or drop a link, or choose Save to Woven Matter from the Share menu."
                 : "Search by site, title, address or note.")
                .foregroundStyle(WovenPalette.mutedForeground).font(.callout)
        }
        .multilineTextAlignment(.center)
        .frame(maxWidth: .infinity).padding(.top, 48)
    }

    private func row(_ item: VaultItem) -> some View {
        let url = VaultItem.webURL(item.url)
        let host = url?.host() ?? item.url
        return HStack(spacing: 6) {
            Button {
                guard let url else { return }
                #if os(macOS)
                NSWorkspace.shared.open(url)
                #else
                UIApplication.shared.open(url)
                #endif
            } label: {
                VStack(alignment: .leading, spacing: 4) {
                    Text(item.title.isEmpty ? item.url : item.title)
                        .font(.body.weight(.medium)).lineLimit(2)
                    if !item.note.isEmpty {
                        Text(item.note).font(.callout).lineLimit(2)
                    }
                    HStack(spacing: 6) {
                        Text(host).lineLimit(1)
                        Text("·")
                        Text(shortTime(item.savedAt))
                    }
                    .font(.caption)
                    .foregroundStyle(WovenPalette.mutedForeground)
                }
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("vault-link")
            Button {
                ask("Please explain this link from my Vault. If you can’t access it, tell me.\n\n\(item.url)")
            } label: {
                LucideIcon(glyph: .messageSquare, size: 17).frame(width: 44, height: 44)
            }
            .buttonStyle(WovenIconButtonStyle()).accessibilityLabel("Ask agent").help("Ask agent")
            Menu {
                Button("Edit title and note") { editing = item }
                Button("Copy link") {
                    #if os(macOS)
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(item.url, forType: .string)
                    #else
                    UIPasteboard.general.string = item.url
                    #endif
                }
                Button("Remove from Vault", role: .destructive) { removing = item }
            } label: {
                Image(systemName: "ellipsis").frame(width: 44, height: 44).contentShape(Rectangle())
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .accessibilityLabel("Link options")
        }
        .padding(.vertical, 10)
    }

    private func pager(_ more: Bool) -> some View {
        HStack {
            Button("Previous") { page -= 1 }.disabled(page == 0)
            Spacer()
            Text("Page \(page + 1)").foregroundStyle(WovenPalette.mutedForeground)
            Spacer()
            Button("Next") { page += 1 }.disabled(!more)
        }
        .buttonStyle(WovenQuietButtonStyle()).padding(.top, 16)
    }
}

private struct VaultEditor: View {
    let item: VaultItem
    let vault: VaultStore
    @Environment(\.dismiss) private var dismiss
    @Environment(\.wovenTheme) private var theme
    @State private var title = ""
    @State private var note = ""
    @State private var error: String?
    @State private var saving = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Edit link").font(.headline)
            Text(item.url).lineLimit(3).foregroundStyle(WovenPalette.mutedForeground).textSelection(.enabled)
            TextField("Title", text: $title).wovenInput()
            TextField("Note", text: $note, axis: .vertical)
                .lineLimit(3...8).wovenInput().scrollIndicators(.never)
            if let error { Text(error).foregroundStyle(WovenPalette.danger) }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.buttonStyle(WovenQuietButtonStyle()).keyboardShortcut(.cancelAction)
                Button("Save") {
                    saving = true
                    Task {
                        defer { saving = false }
                        do {
                            _ = try await vault.call(EditVaultItem(id: item.id, title: title, note: note))
                            dismiss()
                        } catch { self.error = DatabasesStore.message(error) }
                    }
                }
                .buttonStyle(WovenPrimaryButtonStyle()).keyboardShortcut(.defaultAction).disabled(saving)
            }
        }
        .padding(22)
        #if os(macOS)
        .frame(width: 420)
        #else
        .presentationDetents([.medium, .large])
        #endif
        .background(theme.palette.workspace)
        .onAppear { title = item.title; note = item.note }
    }
}
