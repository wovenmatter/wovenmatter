import SwiftUI
import UniformTypeIdentifiers
import WovenProtocol
#if os(iOS)
import QuickLook
#endif

/// The same saved links and original files on both platforms.
struct VaultSurface: View {
    let vault: VaultStore
    #if os(macOS)
    let assets: WorkspaceAssetSession
    let toolbar: LibraryToolbar
    @Binding var address: String
    @Binding var query: String
    @Binding var page: Int
    @State private var selected: VaultItem?
    #else
    @State private var preview: URL?
    @State private var address = ""
    @State private var query = ""
    @State private var page = 0
    #endif
    let ask: (String, AgentMessageAttachmentDraft?) -> Void
    @Environment(\.wovenTheme) private var theme
    @State private var result: SearchVault.Reply?
    @State private var loadError: String?
    @State private var saved: UUID?
    @State private var error: String?
    @State private var editing: VaultItem?
    @State private var removing: VaultItem?
    @State private var discarding: VaultInbox.Unreadable?
    @State private var saving = false
    @State private var picking = false
    @State private var targeted = false
    @State private var preparing: String?
    @FocusState private var enteringLink: Bool

    private struct LoadKey: Equatable {
        let query: String
        let page: Int
        let revision: Int
    }

    private var loadKey: LoadKey { LoadKey(query: query, page: page, revision: vault.revision) }

    var body: some View {
        collection
            #if os(macOS)
            // Keep this window's search, page and exact scroll position on Back.
            .opacity(selected == nil ? 1 : 0)
            .disabled(selected != nil)
            .allowsHitTesting(selected == nil)
            .accessibilityHidden(selected != nil)
            .overlay {
                if let selected {
                    let item = result?.items.first { $0.id == selected.id } ?? selected
                    VaultItemPage(item: item, vault: vault, assets: assets, insets: toolbar.insets,
                                  back: { self.selected = nil }) {
                        askButton(item)
                    }
                    .id(item.id)
                }
            }
            #endif
            .alert("Vault", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
                Button("OK") { error = nil }
            } message: { Text(error ?? "") }
    }

    private var collection: some View {
        VStack(spacing: 0) {
            #if os(macOS)
            toolbar
            capture.padding(.horizontal, 20).padding(.bottom, 8)
            #else
            capture
            WovenSearchField(text: $query, prompt: "Search Vault")
                .padding(.vertical, 12)
            #endif
            if let failure = vault.importError {
                HStack {
                    Text("A share is waiting. \(failure)").foregroundStyle(WovenPalette.danger)
                    Button("Retry") { vault.importShares() }.buttonStyle(WovenQuietButtonStyle())
                    if let share = vault.unreadableShare {
                        Button("Discard…", role: .destructive) { discarding = share }
                            .buttonStyle(WovenQuietButtonStyle())
                    }
                }
                .disabled(vault.importing)
                .confirmationDialog("Discard this unreadable share?", isPresented: Binding(
                    get: { discarding != nil }, set: { if !$0 { discarding = nil } }
                ), titleVisibility: .visible, presenting: discarding) { share in
                    Button("Discard share", role: .destructive) { vault.discard(share) }
                } message: { _ in Text("This removes the queued copy from this device. You can share it again from the original app.") }
                #if os(macOS)
                .padding(.horizontal, 20)
                #endif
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
                #if os(macOS)
                .padding(.horizontal, 20)
                #endif
                .padding(.bottom, 24)
            }
            .scrollIndicators(.never)
            .scrollDismissesKeyboard(.interactively)
            .id(page)
            .id(saved)
        }
        #if os(macOS)
        .background(theme.palette.workspace)
        #else
        .padding(.horizontal, 18).padding(.top, 10)
        .frame(maxWidth: 760).frame(maxWidth: .infinity)
        .navigationTitle("Vault").navigationBarTitleDisplayMode(.inline)
        .quickLookPreview($preview)
        #endif
        .contentShape(Rectangle())
        .onDrop(of: [.fileURL, .url, .image, .data, .plainText], isTargeted: $targeted) { providers in
            guard !saving, !providers.isEmpty else { return false }
            let drops = providers.map { VaultCapture.beginLoading($0) }
            save(drops.count) { try await drops[$0]() }
            return true
        }
        .overlay {
            if targeted {
                RoundedRectangle(cornerRadius: 12).strokeBorder(Color.accentColor, lineWidth: 2)
                    .padding(6).allowsHitTesting(false)
            }
        }
        .fileImporter(isPresented: $picking, allowedContentTypes: [.item], allowsMultipleSelection: true) { selection in
            switch selection {
            case .success(let urls):
                save(urls.count) { .file(try await VaultCapture.read(urls[$0])) }
            case .failure(let failure):
                error = failure.localizedDescription
            }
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
        .confirmationDialog("Remove this item from Vault on all devices?", isPresented: Binding(
            get: { removing != nil }, set: { if !$0 { removing = nil } }
        ), titleVisibility: .visible, presenting: removing) { item in
            Button("Remove from Vault", role: .destructive) {
                Task {
                    do { _ = try await vault.call(DeleteVaultItem(id: item.id)) }
                    catch { self.error = DatabasesStore.message(error) }
                }
            }
        } message: { item in Text(item.attachment?.name ?? item.url) }
        .sheet(item: $editing) { item in
            VaultEditor(item: item, vault: vault)
                .environment(\.wovenTheme, theme)
                .preferredColorScheme(theme.colorScheme)
        }
    }

    private var capture: some View {
        HStack(spacing: 8) {
            Button { picking = true } label: {
                if saving {
                    ProgressView().controlSize(.small)
                } else {
                    Image(systemName: "paperclip").frame(width: 32, height: 32)
                }
            }
            .buttonStyle(WovenIconButtonStyle()).disabled(saving)
            .accessibilityLabel("Add files").help("Add files")
            .accessibilityIdentifier("vault-add-files")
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
        save(1, clearing: address) { _ in .link(link) }
    }

    /// Process one file at a time and keep the rest of a drop when one fails.
    private func save(_ count: Int, clearing input: String? = nil,
                      load: @escaping @MainActor (Int) async throws -> VaultCapture) {
        saving = true
        Task {
            defer { saving = false }
            var failures: [String] = []
            for index in 0..<count {
                do { try await vault.save(load(index)) }
                catch { failures.append(DatabasesStore.message(error)) }
            }
            if failures.count < count {
                if input == address { address = ""; enteringLink = false }
                query = ""
                page = 0
                saved = UUID()
                vault.revision += 1
            }
            if let first = failures.first {
                error = count == 1 ? first : "Saved \(count - failures.count) of \(count). \(first)"
            }
        }
    }

    private var empty: some View {
        VStack(spacing: 8) {
            Text(query.isEmpty ? "Save links and files for later" : "No items match").font(.headline)
            Text(query.isEmpty
                 ? "Drop screenshots, files or links here, or use the paperclip to choose files."
                 : "Search by file name, type, site, title, address or note.")
                .foregroundStyle(WovenPalette.mutedForeground).font(.callout)
        }
        .multilineTextAlignment(.center)
        .frame(maxWidth: .infinity).padding(.top, 48)
    }

    private func open(_ item: VaultItem) {
        #if os(macOS)
        selected = item
        #else
        if let file = item.attachment {
            preparing = item.id
            Task {
                defer { preparing = nil }
                do { preview = try await vault.file(file) }
                catch { self.error = DatabasesStore.message(error) }
            }
        } else if let url = VaultItem.webURL(item.url) {
            UIApplication.shared.open(url)
        }
        #endif
    }

    private func askButton(_ item: VaultItem) -> some View {
        Button {
            if let file = item.attachment {
                preparing = item.id
                Task {
                    defer { preparing = nil }
                    do {
                        let draft = try await vault.draft(file)
                        ask("Please explain this file from my Vault.", draft)
                    } catch { self.error = DatabasesStore.message(error) }
                }
            } else if VaultItem.webURL(item.url) != nil {
                ask("Please explain this link from my Vault. If you can’t access it, tell me.\n\n\(item.url)", nil)
            }
        } label: {
            Group {
                if preparing == item.id { ProgressView().controlSize(.small) }
                else { LucideIcon(glyph: .messageSquare, size: 17) }
            }
            .frame(width: 44, height: 44)
        }
        .disabled(preparing != nil)
        .buttonStyle(WovenIconButtonStyle()).accessibilityLabel("Ask agent").help("Ask agent")
    }

    private func row(_ item: VaultItem) -> some View {
        let source = item.attachment?.name ?? item.url
        return HStack(spacing: 6) {
            Button { open(item) } label: {
                HStack(spacing: 10) {
                    if let file = item.attachment {
                        Image(systemName: file.mimeType.hasPrefix("image/") ? "photo" : "doc")
                            .foregroundStyle(WovenPalette.mutedForeground).frame(width: 28)
                    }
                    VStack(alignment: .leading, spacing: 4) {
                        Text(item.title.isEmpty ? source : item.title)
                            .font(.body.weight(.medium)).lineLimit(2)
                        if !item.note.isEmpty {
                            Text(item.note).font(.callout).lineLimit(2)
                        }
                        HStack(spacing: 6) {
                            if let file = item.attachment {
                                let type = UTType(mimeType: file.mimeType)?.localizedDescription ?? file.mimeType
                                Text(item.title.isEmpty ? type : file.name).lineLimit(1)
                                Text("·")
                                Text(ByteCountFormatter.string(fromByteCount: file.size, countStyle: .file))
                            } else {
                                Text(VaultItem.webURL(item.url)?.host() ?? item.url).lineLimit(1)
                            }
                            Text("·")
                            Text(shortTime(item.savedAt))
                        }
                        .font(.caption)
                        .foregroundStyle(WovenPalette.mutedForeground)
                    }
                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier(item.attachment == nil ? "vault-link" : "vault-file")
            askButton(item)
            Menu {
                Button("Edit title and note") { editing = item }
                if item.attachment == nil {
                    Button("Copy link") {
                        #if os(macOS)
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(item.url, forType: .string)
                        #else
                        UIPasteboard.general.string = item.url
                        #endif
                    }
                }
                Button("Remove from Vault", role: .destructive) { removing = item }
            } label: {
                Image(systemName: "ellipsis").frame(width: 44, height: 44).contentShape(Rectangle())
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .accessibilityLabel("Item options")
        }
        .disabled(preparing != nil)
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
            Text("Edit title and note").font(.headline)
            Text(item.attachment?.name ?? item.url).lineLimit(3).foregroundStyle(WovenPalette.mutedForeground).textSelection(.enabled)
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
