import SwiftUI

/// Where the Databases page goes: one database's tables, then one table's rows.
enum DatabasesRoute: Hashable {
    case database(machineID: String, databaseID: String)
    case table(machineID: String, databaseID: String, table: String)
}

/// The Mac's Databases page on a phone: every database, grouped under the
/// machine that holds it, as the shared `DatabasesStore` lists them. A device
/// holds none of its own; the store asks a connected machine's server, which
/// lists every machine's databases and reads another's from its latest copy.
/// Open one for its tables, and a table for its rows, read-only.
struct DatabasesPage: View {
    @Bindable var model: MobileModel
    /// Machine headings folded away, kept between launches.
    @AppStorage("wovenmatter.mobile.databases.collapsed") private var collapsedRaw = ""

    private var store: DatabasesStore { model.app.databases }
    private var machines: MachinesStore { model.app.machines }
    private var anyOnline: Bool { machines.connectedMachines.contains(where: \.isOnline) }

    var body: some View {
        Group {
            if !machines.isConnected {
                DatabasesEmptyState(model: model, reason: .noMachine)
            } else if !anyOnline {
                DatabasesEmptyState(model: model, reason: .noneOnline)
            } else {
                list
            }
        }
        .mobilePageSurface()
        .navigationTitle("Databases")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if anyOnline {
                ToolbarItem(placement: .topBarTrailing) {
                    DatabasesRefreshButton(isRefreshing: store.isRefreshing) { Task { await store.refresh() } }
                }
            }
        }
        .navigationDestination(for: DatabasesRoute.self) { route in
            switch route {
            case let .database(machineID, databaseID):
                DatabasesTablesPage(model: model, machineID: machineID, databaseID: databaseID)
            case let .table(machineID, databaseID, table):
                DatabasesRowsPage(model: model, machineID: machineID, databaseID: databaseID, table: table)
            }
        }
        .task { await store.refresh() }
        // A machine that comes online after the page opened lists them.
        .onChange(of: anyOnline) { _, online in
            if online { Task { await store.refresh() } }
        }
    }

    // MARK: List

    /// Each machine the device is connected to, and any other that owns a
    /// database, in the store's order.
    private var sources: [DatabaseSource] {
        let connected = Set(machines.connectedMachines.map(\.id))
        return store.snapshot.sources.filter { connected.contains($0.id) || !$0.databases.isEmpty }
    }

    /// The list could not be read from an online machine: it failed, not the machine.
    private var listError: String? {
        let online = Set(machines.connectedMachines.filter(\.isOnline).map(\.id))
        return store.snapshot.sources.first { online.contains($0.id) && $0.error != nil }?.error
    }

    private var list: some View {
        List {
            if let listError {
                DatabasesNotice(text: listError, retry: { Task { await store.refresh() } }).folderRow()
            } else if store.snapshot.sources.isEmpty {
                FolderCaption(store.isRefreshing ? "Reading databases…" : "No databases").folderRow()
            } else if store.snapshot.databases.isEmpty {
                FolderCaption("No databases yet. Agents make them on your machines with Woven Matter’s database tools.")
                    .folderRow()
                    .accessibilityIdentifier("databases-none")
            }
            if listError == nil {
                ForEach(sources) { section($0) }
            }
        }
        .folderList()
        .refreshable { await store.refresh() }
        .accessibilityIdentifier("databases-list")
    }

    @ViewBuilder private func section(_ source: DatabaseSource) -> some View {
        let online = machines.machine(id: source.id)?.isOnline == true
        FolderHeading(title: source.name, detail: detail(source, online: online), expanded: isExpanded(source.id)) {
            toggle(source.id)
        }
        .folderRow()
        .padding(.top, 4)
        .accessibilityIdentifier("databases-machine-\(source.id)")
        if isExpanded(source.id) {
            if source.databases.isEmpty {
                FolderCaption(online ? "No databases" : "Offline. Its databases show when it is back.").folderRow(indent: 8)
            }
            ForEach(source.databases) { database in
                NavigationLink(value: DatabasesRoute.database(machineID: database.machineID, databaseID: database.databaseID)) {
                    FolderRowLabel(title: database.name, subtitle: DatabaseFreshness.description(database)) {
                        FolderGlyph(glyph: .database).foregroundStyle(WovenPalette.primary)
                    }
                }
                .buttonStyle(FolderRowButtonStyle())
                .accessibilityIdentifier("databases-database-\(database.databaseID)")
                .folderRow(indent: 8)
            }
        }
    }

    /// The machine's kind, how many it holds, and whether it is away.
    private func detail(_ source: DatabaseSource, online: Bool) -> String {
        let count = "\(source.databases.count) \(source.databases.count == 1 ? "database" : "databases")"
        return online ? count : "Offline · \(count)"
    }

    private var collapsed: Set<String> { Set(collapsedRaw.split(separator: "\n").map(String.init)) }

    private func isExpanded(_ key: String) -> Bool { !collapsed.contains(key) }

    private func toggle(_ key: String) {
        var keys = collapsed
        if keys.contains(key) { keys.remove(key) } else { keys.insert(key) }
        collapsedRaw = keys.sorted().joined(separator: "\n")
    }
}

/// With no machine to ask: databases live on machines, and the way to connect one.
private struct DatabasesEmptyState: View {
    enum Reason { case noMachine, noneOnline }

    @Bindable var model: MobileModel
    let reason: Reason

    var body: some View {
        ScrollView {
            VStack(spacing: 0) {
                ZStack {
                    Circle().fill(WovenPalette.primaryFill).frame(width: 64, height: 64)
                    LucideIcon(glyph: .database, size: 26).foregroundStyle(WovenPalette.primaryForeground)
                }
                .accessibilityHidden(true)
                Text("Your databases")
                    .font(.title3.weight(.semibold))
                    .padding(.top, 18)
                Text(reason == .noMachine
                     ? "Databases live on your Macs and Linux machines, where agents make and update them for your notes, pages, sheets and apps. Connect your Mac to browse them here."
                     : "Databases live on your Macs and Linux machines. None of them is online right now; their databases show here when one is.")
                    .font(.callout)
                    .foregroundStyle(WovenPalette.mutedForeground)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: 360)
                    .padding(.top, 8)
                if reason == .noMachine {
                    Button("Connect your Mac") { model.openSettings(.connectMachine) }
                        .buttonStyle(WovenPrimaryButtonStyle())
                        .padding(.top, 22)
                        .accessibilityIdentifier("databases-connect-mac")
                }
            }
            .padding(.horizontal, 28)
            .padding(.vertical, 48)
            .frame(maxWidth: .infinity)
        }
        .defaultScrollAnchor(.center)
        .accessibilityIdentifier("databases-empty-state")
    }
}

/// The toolbar's refresh, a spinner while it runs.
struct DatabasesRefreshButton: View {
    let isRefreshing: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Group {
                if isRefreshing {
                    ProgressView()
                } else {
                    Image(LucideGlyph.rotate.rawValue).renderingMode(.template)
                }
            }
            .frame(minWidth: 44, minHeight: 44)
        }
        .disabled(isRefreshing)
        .accessibilityLabel(isRefreshing ? "Refreshing" : "Refresh")
        .accessibilityIdentifier("databases-refresh")
    }
}

/// A read that failed, in the server's words, with Try again.
struct DatabasesNotice: View {
    let text: String
    let retry: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                LucideIcon(glyph: .alertTriangle, size: 14).foregroundStyle(WovenPalette.warning)
                Text(text)
                    .font(.callout)
                    .foregroundStyle(WovenPalette.foreground)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Button("Try again", action: retry)
                .buttonStyle(WovenQuietButtonStyle())
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 10)
        .padding(.vertical, 10)
        .accessibilityIdentifier("databases-error")
    }
}
