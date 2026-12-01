import SwiftUI
import WovenProtocol

/// Every link, image and file exchanged with agents, in one stream, under
/// search and one row of filter menus. Each menu narrows the list; nothing
/// chosen in one is no filter.
struct LibrarySurface: View {
    @Environment(\.wovenTheme) private var theme
    @Environment(\.openDocumentPreview) private var openPreview
    @Bindable var library: LibraryItemsStore
    let thisMachineID: String?
    let onShowInConversation: (WorkspaceLibraryItem) -> Void

    private var query: LibraryQuery { library.query }

    var body: some View {
        VStack(spacing: 0) {
            header
            stream
        }
        .background(theme.palette.workspace)
        // A click anywhere off the search field ends typing in it.
        .formFocusDismissal {}
        .task(id: LoadKey(query: query, revision: library.revision, page: library.page)) {
            try? await Task.sleep(for: .milliseconds(150))
            guard !Task.isCancelled else { return }
            await library.load(query: query)
        }
        // Other filters or words start again from the first page.
        .onChange(of: query) { _, _ in library.page = 0 }
    }

    private struct LoadKey: Equatable {
        let query: LibraryQuery
        let revision: Int
        let page: Int
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                LucideIcon(glyph: .libraryBigControl, size: 18)
                    .foregroundStyle(WovenPalette.primary).frame(width: 36, height: 36)
                    .background(WovenPalette.muted).clipShape(DesktopShapes.card)
                Text("Library").font(.system(size: 22, weight: .semibold)).tracking(-0.3)
                Spacer()
                filter(query.oldestFirst ? "Oldest first" : "Newest first", active: false, help: "Order") {
                    choice("Newest first", on: !query.oldestFirst) { library.query.oldestFirst = false }
                    choice("Oldest first", on: query.oldestFirst) { library.query.oldestFirst = true }
                }
            }
            WovenSearchField(text: $library.query.search, prompt: "Search Library")
            HStack(spacing: 16) {
                senderFilter
                workspaceFilter
                agentFilter
                kindFilter
                timeFilter
                Spacer(minLength: 0)
            }
            HStack {
                Text(itemCount).font(.system(size: 12)).foregroundStyle(WovenPalette.mutedForeground)
                Spacer()
                if query.isFiltered {
                    Button("Clear filters") {
                        var cleared = LibraryQuery()
                        cleared.oldestFirst = query.oldestFirst
                        library.query = cleared
                    }
                    .buttonStyle(WovenQuietButtonStyle())
                }
            }
            // As tall with Clear filters as without, so the list never moves.
            .frame(height: 28)
        }
        .padding(.horizontal, 32).padding(.top, 44).padding(.bottom, 12)
    }

    // MARK: Filters

    private var senderFilter: some View {
        filter(query.sender?.title ?? "All senders", active: query.sender != nil, help: "Sender") {
            choice("All senders", on: query.sender == nil) { library.query.sender = nil }
            Divider()
            ForEach(LibrarySender.allCases, id: \.self) { sender in
                choice(sender.title, on: query.sender == sender) { library.query.sender = sender }
            }
        }
    }

    /// The workspaces, this Mac first, each with its folders indented under it.
    private var workspaceFilter: some View {
        filter(workspaceLabel, active: !query.places.isEmpty, help: "Workspace") {
            choice("All workspaces", on: query.places.isEmpty) { library.query.places = [] }
            Divider()
            ForEach(machineIDs, id: \.self) { machineID in
                Toggle(workspaceName(machineID), isOn: workspaceToggle(machineID))
                ForEach(folders(of: machineID), id: \.self) { place in
                    Toggle("\u{2003}" + library.folderName(place), isOn: folderToggle(place))
                }
            }
        }
    }

    private var agentFilter: some View {
        filter(label(query.runtimes, all: "All agents", plural: "agent types", name: LibraryAgentType.name),
               active: !query.runtimes.isEmpty, help: "Agent type") {
            choice("All agents", on: query.runtimes.isEmpty) { library.query.runtimes = [] }
            Divider()
            ForEach(LibraryAgentType.all, id: \.self) { runtime in
                Toggle(LibraryAgentType.name(runtime), isOn: toggle(\.runtimes, runtime))
            }
        }
    }

    private var kindFilter: some View {
        filter(label(query.kinds, all: "All types", plural: "types", name: \.title), active: !query.kinds.isEmpty,
               help: "Type") {
            choice("All types", on: query.kinds.isEmpty) { library.query.kinds = [] }
            Divider()
            ForEach(LibraryItemKind.allCases, id: \.self) { kind in
                Toggle(kind.title, isOn: toggle(\.kinds, kind))
            }
        }
    }

    private var timeFilter: some View {
        filter(query.dateRange.title, active: query.dateRange != .all, help: "Time span") {
            choice(LibraryDateRange.all.title, on: query.dateRange == .all) { library.query.dateRange = .all }
            Divider()
            ForEach(LibraryDateRange.allCases.filter { $0 != .all }) { range in
                choice(range.title, on: query.dateRange == range) { library.query.dateRange = range }
            }
        }
    }

    /// One filter: a menu whose label says what it shows, and a checkmark on
    /// each choice in effect. Every filter in the row is drawn this way.
    private func filter<Content: View>(_ title: String, active: Bool, help: String,
                                       @ViewBuilder content: () -> Content) -> some View {
        let items = content()
        // The app's switch style would draw each choice as a dead row: menus take native checkmarks.
        return Menu { items.toggleStyle(.automatic) } label: {
            Text(title)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(active ? WovenPalette.primary : WovenPalette.foreground)
                .lineLimit(1)
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .help(help)
        .accessibilityLabel(help)
        .accessibilityValue(title)
    }

    /// A choice that is one of several: checked while it is the one in effect.
    private func choice(_ title: String, on: Bool, select: @escaping () -> Void) -> some View {
        Toggle(title, isOn: Binding(get: { on }, set: { _ in select() }))
    }

    private func label<Value: Hashable>(_ chosen: Set<Value>, all: String, plural: String,
                                        name: (Value) -> String) -> String {
        switch chosen.count {
        case 0: all
        case 1: name(chosen.first!)
        default: "\(chosen.count) \(plural)"
        }
    }

    /// A workspace, one folder, several folders of one workspace, or a count.
    private var workspaceLabel: String {
        let chosen = query.places
        let machines = Set(chosen.compactMap(\.machineID))
        guard machines.count == 1, let machineID = machines.first else {
            return chosen.isEmpty ? "All workspaces" : "\(machines.count) workspaces"
        }
        let folders = chosen.filter { $0.folderID != nil }
        switch folders.count {
        case 0: return workspaceName(machineID)
        case 1: return library.folderName(folders.first!)
        default: return "\(folders.count) folders"
        }
    }

    /// This Mac's own workspace, or another machine's as the sidebar names it.
    private func workspaceName(_ machineID: String) -> String {
        machineID == thisMachineID ? "This Mac" : library.workspaceName(machineID)
    }

    private func isChosen(_ machineID: String) -> Bool { query.places.contains { $0.machineID == machineID } }

    /// Places with items, and any chosen that no longer have them, so a filter can always be turned off.
    private var places: [LibraryPlace] {
        library.places + query.places.filter { !library.places.contains($0) && $0.folderID != nil }
    }

    /// This Mac first, then the other machines by name.
    private var machineIDs: [String] {
        var seen = Set<String>()
        let chosen = query.places.compactMap(\.machineID)
        return (places.compactMap(\.machineID) + chosen).filter { seen.insert($0).inserted }.sorted { first, second in
            if (first == thisMachineID) != (second == thisMachineID) { return first == thisMachineID }
            return library.workspaceName(first).localizedStandardCompare(library.workspaceName(second)) == .orderedAscending
        }
    }

    /// A machine's folders with items, by name, with No folder last.
    private func folders(of machineID: String) -> [LibraryPlace] {
        places.filter { $0.machineID == machineID && $0.folderID != nil }.sorted { first, second in
            if (first.folderID == "") != (second.folderID == "") { return second.folderID == "" }
            return library.folderName(first).localizedStandardCompare(library.folderName(second)) == .orderedAscending
        }
    }

    private func toggle<Value: Hashable>(_ path: WritableKeyPath<LibraryQuery, Set<Value>>, _ value: Value) -> Binding<Bool> {
        Binding(get: { library.query[keyPath: path].contains(value) }, set: { on in
            if on { library.query[keyPath: path].insert(value) } else { library.query[keyPath: path].remove(value) }
        })
    }

    /// A workspace: choosing it takes all its folders; leaving it drops them.
    private func workspaceToggle(_ machineID: String) -> Binding<Bool> {
        Binding(get: { isChosen(machineID) }, set: { on in
            library.query.places = library.query.places.filter { $0.machineID != machineID }
            if on { library.query.places.insert(LibraryPlace(machineID: machineID)) }
        })
    }

    /// One folder: choosing it narrows its workspace to the folders chosen.
    /// A workspace with none of its folders chosen shows all of them.
    private func folderToggle(_ place: LibraryPlace) -> Binding<Bool> {
        let whole = LibraryPlace(machineID: place.machineID)
        return Binding(get: { library.query.places.contains(place) }, set: { on in
            var chosen = library.query.places
            chosen.remove(whole)
            if on { chosen.insert(place) } else { chosen.remove(place) }
            if !chosen.contains(where: { $0.machineID == place.machineID }) { chosen.insert(whole) }
            library.query.places = chosen
        })
    }

    // MARK: Items

    @ViewBuilder private var stream: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let error = library.error ?? library.loadError {
                HStack {
                    Text(error).font(.system(size: 12)).textSelection(.enabled)
                    Spacer()
                    Button("Dismiss") { library.dismissError() }.buttonStyle(WovenQuietButtonStyle())
                }
                .padding(.horizontal, 32).padding(.vertical, 8)
            }
            if !library.loaded && library.items.isEmpty {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if library.items.isEmpty {
                ConversationEmptyState(
                    icon: .libraryBigControl,
                    title: library.places.isEmpty ? "Nothing in your Library yet" : "No matching items",
                    detail: library.places.isEmpty
                        ? "Links, images and files you and your agents send each other will appear here."
                        : "Change the filters or search to find an item."
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: 8) {
                        ForEach(library.items) { item in
                            LibraryRow(
                                item: item,
                                preparing: library.preparing.contains(item.id),
                                onOpen: { if let openPreview { library.open(item, onOpenFile: openPreview) } },
                                onDownload: { library.download(item) },
                                onShowInConversation: { onShowInConversation(item) })
                        }
                        if library.page > 0 || library.hasNextPage { pager.padding(.top, 8) }
                    }
                    .padding(.horizontal, 32).padding(.top, 4).padding(.bottom, 32)
                }
                .scrollIndicators(.never)
                // A new page opens at its top.
                .id(library.page)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }

    /// The pages, as Dictation History moves through its own.
    private var pager: some View {
        HStack(spacing: 8) {
            if library.page > 0 {
                Button { library.page = 0 } label: {
                    LucideIcon(glyph: .chevronsLeft, size: 16).frame(width: 32, height: 32)
                }.accessibilityLabel("First page").help("First page")
            } else {
                Color.clear.frame(width: 32, height: 32).accessibilityHidden(true)
            }
            Button { library.page -= 1 } label: {
                LucideIcon(glyph: .arrowLeft, size: 16).frame(width: 32, height: 32)
            }.disabled(library.page == 0).accessibilityLabel("Previous page").help("Previous page")
            Text("Page \(library.page + 1)").font(.settingsBody).monospacedDigit()
                .foregroundStyle(WovenPalette.mutedForeground).fixedSize()
            Button { library.page += 1 } label: {
                LucideIcon(glyph: .arrowRight, size: 16).frame(width: 32, height: 32)
            }.disabled(!library.hasNextPage).accessibilityLabel("Next page").help("Next page")
            // Balance the first-page slot so the page number stays centered.
            Color.clear.frame(width: 32, height: 32).accessibilityHidden(true)
        }
        .buttonStyle(WovenIconButtonStyle()).frame(maxWidth: .infinity)
    }

    /// How many items this page shows, and which of all those that match.
    private var itemCount: String {
        let count = library.items.count
        guard library.page > 0 || library.hasNextPage else { return "\(count) \(count == 1 ? "item" : "items")" }
        let first = library.page * LibraryItemsStore.pageSize + 1
        return "Items \(first)–\(first + count - 1)"
    }
}

private struct LibraryRow: View {
    @Environment(\.wovenTheme) private var theme
    let item: WorkspaceLibraryItem
    let preparing: Bool
    let onOpen: () -> Void
    let onDownload: () -> Void
    let onShowInConversation: () -> Void

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 14) {
                details
                Spacer(minLength: 10)
                actions
            }
            VStack(alignment: .leading, spacing: 12) {
                details
                actions
            }
        }
        .padding(14).frame(maxWidth: .infinity, alignment: .leading)
        .background(theme.palette.themeWhisper).clipShape(DesktopShapes.card)
        .contextMenu {
            Button(item.kind == .link ? "Open in browser" : "Preview", action: onOpen)
            if item.kind != .link { Button("Download…", action: onDownload) }
            Button("Show in conversation", action: onShowInConversation)
            if let url = item.webURL {
                Button("Copy link") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(url.absoluteString, forType: .string)
                }
            }
        }
    }

    private var icon: String {
        switch item.kind {
        case .link: "link"
        case .image: "photo"
        case .file: "doc"
        }
    }

    private var details: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: icon)
                .font(.system(size: 20)).foregroundStyle(WovenPalette.primary).frame(width: 36, height: 40)
            VStack(alignment: .leading, spacing: 4) {
                Button(action: onOpen) {
                    Text(item.title)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(item.kind == .link ? WovenPalette.success : WovenPalette.foreground)
                        .lineLimit(2).multilineTextAlignment(.leading)
                }
                .buttonStyle(.plain)
                .help(item.webURL?.absoluteString ?? "Preview \(item.title)")
                if !item.detail.isEmpty {
                    Text(item.detail).font(.system(size: 11)).foregroundStyle(WovenPalette.mutedForeground).lineLimit(1)
                }
                Text("\(item.sender.title) · \(item.agentName) · \(item.placeName)")
                    .font(.system(size: 11)).foregroundStyle(WovenPalette.mutedForeground).lineLimit(1)
                Text("\(item.conversationTitle) · \(item.sentAt.formatted(date: .abbreviated, time: .shortened))")
                    .font(.system(size: 11)).foregroundStyle(WovenPalette.mutedForeground).lineLimit(1)
            }
        }
    }

    private var actions: some View {
        HStack(spacing: 8) {
            if preparing { ProgressView().controlSize(.small) }
            if item.kind == .link {
                Button("Open", action: onOpen).buttonStyle(WovenQuietButtonStyle())
            } else {
                Button("Preview", action: onOpen).buttonStyle(WovenQuietButtonStyle()).disabled(preparing)
                Button("Download", action: onDownload).buttonStyle(WovenQuietButtonStyle()).disabled(preparing)
            }
            Button("Show in conversation", action: onShowInConversation).buttonStyle(WovenQuietButtonStyle())
        }
        .fixedSize()
    }
}

/// The message an item came from, for a chat no longer in the sidebar.
struct LibrarySourceSheet: View {
    @Environment(\.dismiss) private var dismiss
    let item: WorkspaceLibraryItem
    let model: ApplicationModel
    @State private var content = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Text(item.conversationTitle).font(.title2)
                Spacer()
                Button("Done") { dismiss() }
            }
            Text(item.sentAt.formatted(date: .abbreviated, time: .shortened)).font(.caption)
            ScrollView { Text(content).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading) }
                .scrollIndicators(.never)
        }
        .padding(24).frame(width: 640, height: 460)
        .task {
            do {
                content = try await model.library.sourceMessage(item)
            } catch { content = error.localizedDescription }
        }
    }
}
