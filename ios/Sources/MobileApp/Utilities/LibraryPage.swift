import QuickLook
import SwiftUI
import WovenProtocol

/// The Mac's Library page on a device: one stream of the links, images and
/// files exchanged in chats, read from the device's own library (its core
/// keeps the index as a Mac's server does). Under Search Library sits the
/// type selector; the order and the sender, project, agent and time filters
/// are in one menu in the bar. 25 items a page, newest first, with the Mac's
/// pager. A link opens in the browser, an image or file in a preview with its
/// share button, and each item's menu opens the chat it came from. As the
/// Library tab, Scheduled Tasks and Databases sit above it.
struct LibraryPage: View {
    @Bindable var model: MobileModel
    /// The Library tab's root, rather than a page pushed onto a stack.
    var root = false
    @Environment(\.wovenTheme) private var theme
    @State private var preview: URL?
    /// The message an item came from, for a chat the device no longer lists.
    @State private var source: WorkspaceLibraryItem?

    private var library: LibraryItemsStore { model.app.library }
    private var query: LibraryQuery { library.query }

    var body: some View {
        stream
            .mobilePageSurface()
            .mobilePageTitle("Library", root: root) { LibraryFilterMenu(model: model) }
            .task(id: LoadKey(query: query, revision: library.revision, page: library.page,
                              connected: model.deviceID != nil)) {
                try? await Task.sleep(for: .milliseconds(150))
                // As a tab it is there from launch, so it reads once the device's core is connected.
                guard !Task.isCancelled, model.deviceID != nil else { return }
                await library.load(query: query)
            }
            // Other filters or words start again from the first page.
            .onChange(of: query) { _, _ in library.page = 0 }
            .quickLookPreview($preview)
            .sheet(item: $source) { item in
                LibrarySourceMessage(model: model, item: item).sheetTheme(theme)
            }
            .alert("Library", isPresented: Binding(get: { library.error != nil }, set: { if !$0 { library.dismissError() } })) {
                Button("OK", role: .cancel) { library.dismissError() }
            } message: {
                Text(library.error ?? "")
            }
    }

    private struct LoadKey: Equatable {
        let query: LibraryQuery
        let revision: Int
        let page: Int
        let connected: Bool
    }

    private var stream: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                if root {
                    place(.calendarClock, "Scheduled Tasks", identifier: "library-scheduled-tasks") {
                        model.push(.scheduledTasks)
                    }
                    place(.database, "Databases", identifier: "library-databases") { model.push(.databases) }
                        .padding(.bottom, 10)
                }
                VStack(alignment: .leading, spacing: 10) {
                    WovenSearchField(text: Bindable(library).query.search, prompt: "Search Library")
                        .submitLabel(.search)
                        .accessibilityIdentifier("library-search")
                    WovenSegmentedSelector(options: [nil] + LibraryItemKind.allCases.map(Optional.some), selection: kind) {
                        $0?.title ?? "All"
                    }
                    .accessibilityIdentifier("library-kind")
                    HStack {
                        if !library.items.isEmpty {
                            Text(itemCount).font(.footnote).foregroundStyle(WovenPalette.mutedForeground)
                        }
                        Spacer()
                        if query.isFiltered {
                            Button("Clear filters") {
                                var cleared = LibraryQuery()
                                cleared.oldestFirst = query.oldestFirst
                                library.query = cleared
                            }
                            .font(.footnote.weight(.medium))
                            .frame(minHeight: 44)
                            .accessibilityIdentifier("library-clear-filters")
                        }
                    }
                    .frame(minHeight: 44)
                }
                .padding(.horizontal, 10)
                content
            }
            .padding(.horizontal, 8)
            .padding(.top, 8)
            .padding(.bottom, 24)
            .frame(maxWidth: 760)
            .frame(maxWidth: .infinity)
        }
        .scrollIndicators(.never)
        .scrollDismissesKeyboard(.interactively)
        .refreshable { await library.load(query: query) }
        // A new page opens at its top.
        .id(library.page)
    }

    /// A row for a page the Library tab holds, as Home's Bots row.
    private func place(_ glyph: LucideGlyph, _ title: String, identifier: String,
                       action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HomeRowLabel(title: title) { HomeGlyph(glyph: glyph) }
        }
        .buttonStyle(HomeRowButtonStyle())
        .accessibilityIdentifier(identifier)
    }

    @ViewBuilder private var content: some View {
        if let error = library.loadError {
            VStack(alignment: .leading, spacing: 10) {
                Text(error).font(.callout).foregroundStyle(WovenPalette.danger).fixedSize(horizontal: false, vertical: true)
                Button("Try again") {
                    library.dismissError()
                    Task { await library.load(query: query) }
                }
                .buttonStyle(WovenQuietButtonStyle())
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 12)
            .accessibilityIdentifier("library-load-error")
        } else if !library.loaded && library.items.isEmpty {
            ProgressView().frame(maxWidth: .infinity).padding(.top, 48)
        } else if library.items.isEmpty {
            LibraryEmptyState(everythingEmpty: library.places.isEmpty && !query.isFiltered)
        } else {
            ForEach(library.items) { item in
                LibraryItemRow(model: model, item: item, preparing: library.preparing.contains(item.id),
                               open: { open(item) }, openChat: { openChat(item) })
            }
            if library.page > 0 || library.hasNextPage { pager.padding(.top, 12) }
        }
    }

    /// One type, or all of them: the Mac's Type menu as one selector.
    private var kind: Binding<LibraryItemKind?> {
        Binding(get: { query.kinds.count == 1 ? query.kinds.first : nil },
                set: { library.query.kinds = $0.map { [$0] } ?? [] })
    }

    /// The pages, as the Mac's Library moves through them.
    private var pager: some View {
        HStack(spacing: 8) {
            Button { library.page = 0 } label: {
                LucideIcon(glyph: .chevronsLeft, size: 18).frame(width: 44, height: 44)
            }
            .disabled(library.page == 0)
            .opacity(library.page == 0 ? 0 : 1)
            .accessibilityLabel("First page")
            Button { library.page -= 1 } label: {
                LucideIcon(glyph: .arrowLeft, size: 18).frame(width: 44, height: 44)
            }
            .disabled(library.page == 0)
            .accessibilityLabel("Previous page")
            Text("Page \(library.page + 1)").font(.subheadline).monospacedDigit()
                .foregroundStyle(WovenPalette.mutedForeground).fixedSize()
            Button { library.page += 1 } label: {
                LucideIcon(glyph: .arrowRight, size: 18).frame(width: 44, height: 44)
            }
            .disabled(!library.hasNextPage)
            .accessibilityLabel("Next page")
            // Balances the first-page button so the page number stays centred.
            Color.clear.frame(width: 44, height: 44).accessibilityHidden(true)
        }
        .buttonStyle(WovenIconButtonStyle())
        .frame(maxWidth: .infinity)
        .accessibilityIdentifier("library-pager")
    }

    /// How many items this page shows, and which of all those that match.
    private var itemCount: String {
        let count = library.items.count
        guard library.page > 0 || library.hasNextPage else { return "\(count) \(count == 1 ? "item" : "items")" }
        let first = library.page * LibraryItemsStore.pageSize + 1
        return "Items \(first)–\(first + count - 1)"
    }

    private func open(_ item: WorkspaceLibraryItem) {
        library.open(item) { url, _ in preview = url }
    }

    /// The chat the item came from: a bot's channel or thread or the Forum, a
    /// chat, or the message itself for a chat the device no longer lists.
    private func openChat(_ item: WorkspaceLibraryItem) {
        if let chat = item.item.bot {
            let host = model.app.bots.hostMachineID ?? item.item.machineID
            let target: BotTarget = switch chat.kind {
            case .main: BotTarget(machineID: host, botID: chat.botID ?? "")
            case .thread: BotTarget(machineID: host, botID: chat.botID ?? "", conversationID: chat.conversationID)
            case .forum: .forum(machineID: host)
            case .forumThread: .forum(machineID: host, roomID: chat.conversationID)
            }
            model.open(bot: target)
        } else if model.app.workspace.conversation(id: item.conversationID) != nil {
            model.open(sessionID: item.conversationID)
        } else {
            source = item
        }
    }
}

/// The order and every filter but the type, in one menu: each starts with
/// its All choice, then the choices, with a checkmark on each in effect.
private struct LibraryFilterMenu: View {
    let model: MobileModel

    private var library: LibraryItemsStore { model.app.library }
    private var query: LibraryQuery { library.query }

    /// Whether anything but the type and words narrows the list.
    private var narrows: Bool {
        query.sender != nil || !query.places.isEmpty || !query.runtimes.isEmpty || query.dateRange != .all
    }

    var body: some View {
        Menu {
            Picker("Order", selection: Binding(get: { query.oldestFirst }, set: { library.query.oldestFirst = $0 })) {
                Text("Newest first").tag(false)
                Text("Oldest first").tag(true)
            }
            Menu(query.sender?.title ?? "All senders") {
                choice("All senders", on: query.sender == nil) { library.query.sender = nil }
                Divider()
                ForEach(LibrarySender.allCases, id: \.self) { sender in
                    choice(sender.title, on: query.sender == sender) { library.query.sender = sender }
                }
            }
            Menu(projectLabel) {
                choice("All projects", on: query.places.isEmpty) { library.query.places = [] }
                Divider()
                ForEach(places, id: \.self) { place in
                    Toggle(library.placeName(place), isOn: Binding(get: { query.places.contains(place) }, set: { on in
                        if on { library.query.places.insert(place) } else { library.query.places.remove(place) }
                    }))
                }
            }
            Menu(agentLabel) {
                choice("All agents", on: query.runtimes.isEmpty) { library.query.runtimes = [] }
                Divider()
                ForEach(LibraryAgentType.all, id: \.self) { runtime in
                    Toggle(LibraryAgentType.name(runtime), isOn: Binding(get: { query.runtimes.contains(runtime) }, set: { on in
                        if on { library.query.runtimes.insert(runtime) } else { library.query.runtimes.remove(runtime) }
                    }))
                }
            }
            Menu(query.dateRange.title) {
                choice(LibraryDateRange.all.title, on: query.dateRange == .all) { library.query.dateRange = .all }
                Divider()
                ForEach(LibraryDateRange.allCases.filter { $0 != .all }) { range in
                    choice(range.title, on: query.dateRange == range) { library.query.dateRange = range }
                }
            }
        } label: {
            LucideIcon(glyph: .listFilter, size: 20)
                .foregroundStyle(narrows ? WovenPalette.primary : WovenPalette.foreground)
                .frame(minWidth: 44, minHeight: 44)
        }
        .accessibilityLabel("Filters")
        .accessibilityValue(narrows ? "Filtered" : "")
        .accessibilityIdentifier("library-filters")
    }

    private func choice(_ title: String, on: Bool, select: @escaping () -> Void) -> some View {
        Toggle(title, isOn: Binding(get: { on }, set: { _ in select() }))
    }

    private var agentLabel: String {
        switch query.runtimes.count {
        case 0: "All agents"
        case 1: LibraryAgentType.name(query.runtimes.first!)
        default: "\(query.runtimes.count) agent types"
        }
    }

    /// One place, or a count.
    private var projectLabel: String {
        switch query.places.count {
        case 0: "All projects"
        case 1: library.placeName(query.places.first!)
        default: "\(query.places.count) places"
        }
    }

    /// Places with items, and any chosen that no longer have them, so a filter can always be
    /// turned off: projects by name, then No project, then Bots.
    private var places: [LibraryPlace] {
        (library.places + query.places.filter { !library.places.contains($0) }).sorted { first, second in
            func rank(_ place: LibraryPlace) -> Int { place.projectID == nil ? 2 : place.projectID == "" ? 1 : 0 }
            if rank(first) != rank(second) { return rank(first) < rank(second) }
            return library.placeName(first).localizedStandardCompare(library.placeName(second)) == .orderedAscending
        }
    }
}

/// Nothing to show: an empty Library, or nothing that matches.
private struct LibraryEmptyState: View {
    let everythingEmpty: Bool

    var body: some View {
        VStack(spacing: 0) {
            ZStack {
                Circle().fill(WovenPalette.primaryFill).frame(width: 64, height: 64)
                LucideIcon(glyph: .libraryBig, size: 26).foregroundStyle(WovenPalette.primaryForeground)
            }
            .accessibilityHidden(true)
            Text(everythingEmpty ? "Nothing in your Library yet" : "No matching items")
                .font(.title3.weight(.semibold))
                .multilineTextAlignment(.center)
                .padding(.top, 18)
            Text(everythingEmpty
                 ? "Links, images and files you and your agents send each other will appear here."
                 : "Change the filters or search to find an item.")
                .font(.callout)
                .foregroundStyle(WovenPalette.mutedForeground)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: 360)
                .padding(.top, 8)
        }
        .padding(.horizontal, 28)
        .padding(.vertical, 48)
        .frame(maxWidth: .infinity)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("library-empty-state")
    }
}

/// The message an item was sent in, for a chat the device no longer lists.
private struct LibrarySourceMessage: View {
    let model: MobileModel
    let item: WorkspaceLibraryItem
    @Environment(\.dismiss) private var dismiss
    @State private var content = ""

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    Text(item.sentAt.formatted(date: .abbreviated, time: .shortened))
                        .font(.caption).foregroundStyle(WovenPalette.mutedForeground)
                    Text(content).font(.callout).textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(16)
            }
            .scrollIndicators(.never)
            .mobilePageSurface()
            .navigationTitle(item.conversationTitle)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
        }
        .presentationDetents([.medium, .large])
        .task {
            do {
                content = try await model.app.library.sourceMessage(item)
            } catch {
                content = error.localizedDescription
            }
        }
    }
}
