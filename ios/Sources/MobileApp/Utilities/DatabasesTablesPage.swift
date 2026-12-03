import SwiftUI
import WovenProtocol

/// One database: where it lives and when its data last changed, then its
/// tables with their rows and columns. A table opens its rows.
struct DatabasesTablesPage: View {
    @Bindable var model: MobileModel
    let machineID: String
    let databaseID: String
    @State private var described: DatabaseDescription?
    @State private var error: String?
    @State private var isLoading = false

    private var store: DatabasesStore { model.app.databases }
    private var database: AgentDatabase? { store.snapshot.database(sourceID: machineID, databaseID: databaseID) }
    private var machineName: String {
        store.snapshot.sources.first { $0.id == machineID }?.name ?? model.app.machines.machine(id: machineID)?.name ?? ""
    }

    var body: some View {
        List {
            if let database {
                details(database).folderRow()
                if let error {
                    DatabasesNotice(text: error) { Task { await load() } }.folderRow()
                } else if let described {
                    tables(described, database: database)
                } else {
                    FolderCaption("Reading tables…").folderRow()
                }
            } else {
                FolderCaption(store.isRefreshing ? "Reading databases…" : "This database is no longer in your library.")
                    .folderRow()
            }
        }
        .folderList()
        .refreshable {
            await store.refresh()
            await load()
        }
        .mobilePageSurface()
        .navigationTitle(database?.name ?? "Database")
        .navigationSubtitle(machineName)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                DatabasesRefreshButton(isRefreshing: isLoading) { Task { await load() } }
            }
        }
        // Again when the owner publishes new data.
        .task(id: database?.updatedAt) { await load() }
    }

    private func details(_ database: AgentDatabase) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(DatabaseFreshness.description(database))
                .font(.caption)
                .foregroundStyle(database.offline ? WovenPalette.warning : WovenPalette.mutedForeground)
            if let text = described?.database.description, !text.isEmpty {
                Text(text)
                    .font(.callout)
                    .foregroundStyle(WovenPalette.foreground)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if database.offline, described?.fromCopy == true {
                Text("\(machineName) is offline. This is the latest copy it published.")
                    .font(.caption)
                    .foregroundStyle(WovenPalette.mutedForeground)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 10)
        .padding(.top, 4)
        .padding(.bottom, 8)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("databases-details")
    }

    @ViewBuilder private func tables(_ description: DatabaseDescription, database: AgentDatabase) -> some View {
        Text("Tables")
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(WovenPalette.foreground)
            .padding(.horizontal, 10)
            .padding(.top, 8)
            .padding(.bottom, 2)
            .accessibilityAddTraits(.isHeader)
            .folderRow()
        if description.tables.isEmpty {
            FolderCaption("No tables yet").folderRow()
        }
        ForEach(description.tables, id: \.name) { table in
            Button {
                model.push(.databaseTable(machineID: machineID, databaseID: databaseID, table: table.name))
            } label: {
                FolderRowLabel(title: table.name, subtitle: Self.summary(table)) { FolderGlyph(glyph: .columns) }
            }
            .buttonStyle(FolderRowButtonStyle())
            .accessibilityIdentifier("databases-table-\(table.name)")
            .folderRow()
        }
    }

    static func summary(_ table: DatabaseTable) -> String {
        let rows = "\(table.rowCount.formatted()) \(table.rowCount == 1 ? "row" : "rows")"
        return "\(rows) · \(table.columns.count) \(table.columns.count == 1 ? "column" : "columns")"
    }

    private func load() async {
        guard let database, !isLoading else { return }
        isLoading = true
        defer { isLoading = false }
        do {
            described = try await store.describe(database)
            error = nil
        } catch {
            self.error = error.localizedDescription
        }
    }
}
