import SwiftUI
import WovenProtocol

/// One table's rows, read-only, a page at a time: a grid that scrolls both
/// ways under its column names. A row opens with each of its values in full.
struct DatabasesRowsPage: View {
    @Bindable var model: MobileModel
    let machineID: String
    let databaseID: String
    let table: String
    @Environment(\.wovenTheme) private var theme
    @State private var columns: [DatabaseColumn] = []
    @State private var rowCount: Int64?
    @State private var rows: DatabaseRows?
    @State private var page = 0
    @State private var error: String?
    @State private var isLoading = false
    @State private var openRow: DatabasesOpenRow?
    @ScaledMetric(relativeTo: .caption) private var characterWidth: CGFloat = 7.5

    static let pageSize = 50

    private var store: DatabasesStore { model.app.databases }
    private var database: AgentDatabase? { store.snapshot.database(sourceID: machineID, databaseID: databaseID) }

    var body: some View {
        VStack(spacing: 0) {
            pager
            Rectangle().fill(theme.palette.border).frame(height: 0.5)
            content
        }
        .mobilePageSurface()
        .navigationTitle(table)
        .navigationSubtitle(database?.name ?? "")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                DatabasesRefreshButton(isRefreshing: isLoading) { Task { await load() } }
            }
        }
        .task(id: LoadKey(page: page, updatedAt: database?.updatedAt)) { await load() }
        .sheet(item: $openRow) { row in
            DatabasesRowSheet(row: row).sheetTheme(theme)
        }
    }

    // MARK: Pager

    private var pager: some View {
        HStack(spacing: 4) {
            Text(rangeText)
                .font(.footnote.monospacedDigit())
                .foregroundStyle(WovenPalette.mutedForeground)
                .lineLimit(1)
                .accessibilityIdentifier("databases-rows-range")
            Spacer(minLength: 8)
            pageButton(forward: false)
            pageButton(forward: true)
        }
        .padding(.leading, 16)
        .padding(.trailing, 8)
    }

    private var rangeText: String {
        guard let rows else { return isLoading ? "Reading rows…" : "" }
        guard !rows.rows.isEmpty else { return page == 0 ? "No rows" : "No more rows" }
        let first = page * Self.pageSize + 1
        let last = first + rows.rows.count - 1
        let total = rowCount.map { " of \($0.formatted())" } ?? ""
        return "Rows \(first.formatted())–\(last.formatted())\(total)"
    }

    private var hasNext: Bool {
        guard let rows else { return false }
        if let rowCount { return Int64((page + 1) * Self.pageSize) < rowCount }
        return rows.rows.count == Self.pageSize
    }

    private func pageButton(forward: Bool) -> some View {
        Button {
            page += forward ? 1 : -1
        } label: {
            LucideIcon(glyph: forward ? .arrowRight : .arrowLeft, size: 16)
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(WovenIconButtonStyle())
        .disabled(isLoading || (forward ? !hasNext : page == 0))
        .accessibilityLabel(forward ? "Next rows" : "Previous rows")
        .accessibilityIdentifier(forward ? "databases-rows-next" : "databases-rows-previous")
    }

    // MARK: Grid

    @ViewBuilder private var content: some View {
        if let error {
            ScrollView {
                DatabasesNotice(text: error) { Task { await load() } }.padding(.horizontal, 6)
            }
        } else if let rows, !rows.rows.isEmpty {
            grid(rows)
        } else if rows != nil {
            Text(page == 0 ? "This table has no rows." : "No more rows.")
                .font(.callout)
                .foregroundStyle(WovenPalette.mutedForeground)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func grid(_ rows: DatabaseRows) -> some View {
        let widths = Self.widths(rows, characterWidth: characterWidth)
        return ScrollView([.horizontal, .vertical]) {
            LazyVStack(alignment: .leading, spacing: 0, pinnedViews: [.sectionHeaders]) {
                Section {
                    ForEach(Array(rows.rows.enumerated()), id: \.offset) { index, values in
                        Button {
                            openRow = DatabasesOpenRow(number: page * Self.pageSize + index + 1, columns: rows.columns,
                                                       types: types(for: rows.columns), values: values)
                        } label: {
                            line(values, widths: widths, header: false)
                                .background(index.isMultiple(of: 2) ? Color.clear : theme.palette.themeWhisper)
                        }
                        .buttonStyle(FolderRowButtonStyle())
                        .accessibilityLabel("Row \(page * Self.pageSize + index + 1)")
                        .accessibilityValue(zip(rows.columns, values).prefix(3).map { "\($0): \($1)" }.joined(separator: ", "))
                    }
                } header: {
                    line(rows.columns, widths: widths, header: true)
                        .background(theme.palette.workspace)
                        .overlay(alignment: .bottom) { Rectangle().fill(theme.palette.border).frame(height: 0.5) }
                }
            }
            .padding(.horizontal, 8)
            .padding(.bottom, 24)
        }
        .scrollIndicators(.automatic)
        .accessibilityIdentifier("databases-rows-grid")
    }

    private func line(_ values: [String], widths: [CGFloat], header: Bool) -> some View {
        HStack(spacing: 0) {
            ForEach(Array(widths.enumerated()), id: \.offset) { index, width in
                let value = values.indices.contains(index) ? values[index] : ""
                Text(value.isEmpty && !header ? "–" : Self.singleLine(value))
                    .font(header ? .caption.weight(.semibold) : .caption.monospaced())
                    .foregroundStyle(header ? WovenPalette.foreground
                                     : value.isEmpty ? WovenPalette.mutedForeground : WovenPalette.foreground)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .padding(.horizontal, 8)
                    .frame(width: width, alignment: .leading)
            }
        }
        .frame(minHeight: 44)
        .contentShape(Rectangle())
    }

    private func types(for names: [String]) -> [String] {
        names.map { name in columns.first { $0.name == name }?.type ?? "" }
    }

    /// Each column as wide as its longest value or name needs, within limits.
    static func widths(_ rows: DatabaseRows, characterWidth: CGFloat) -> [CGFloat] {
        rows.columns.indices.map { index in
            let longest = rows.rows.reduce(rows.columns[index].count) { longest, values in
                max(longest, values.indices.contains(index) ? min(values[index].count, 40) : 0)
            }
            return min(max(CGFloat(longest) * characterWidth + 16, 64), 300)
        }
    }

    private static func singleLine(_ value: String) -> String {
        value.split(whereSeparator: \.isNewline).first.map(String.init) ?? value
    }

    // MARK: Reading

    private struct LoadKey: Hashable {
        let page: Int
        let updatedAt: Date?
    }

    private func load() async {
        guard let database else {
            error = store.isRefreshing ? nil : "This database is no longer in your library."
            return
        }
        isLoading = true
        defer { isLoading = false }
        do {
            async let described = store.describe(database)
            async let read = store.rows(of: database, table: table, limit: Self.pageSize, offset: page * Self.pageSize)
            let (description, fetched) = try await (described, read)
            let match = description.tables.first { $0.name == table }
            columns = match?.columns ?? []
            rowCount = match?.rowCount
            rows = fetched
            error = nil
        } catch {
            self.error = error.localizedDescription
        }
    }
}

/// A row opened from the grid, with each column's declared type.
struct DatabasesOpenRow: Identifiable {
    let number: Int
    let columns: [String]
    let types: [String]
    let values: [String]

    var id: Int { number }
}

/// One row's values in full, one column under another, selectable.
private struct DatabasesRowSheet: View {
    let row: DatabasesOpenRow
    @Environment(\.dismiss) private var dismiss
    @Environment(\.wovenTheme) private var theme

    var body: some View {
        NavigationStack {
            List {
                ForEach(Array(row.columns.enumerated()), id: \.offset) { index, column in
                    let value = row.values.indices.contains(index) ? row.values[index] : ""
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 6) {
                            Text(column).font(.subheadline.weight(.semibold))
                            if row.types.indices.contains(index), !row.types[index].isEmpty {
                                Text(row.types[index]).font(.caption).foregroundStyle(WovenPalette.mutedForeground)
                            }
                        }
                        Text(value.isEmpty ? "Empty" : value)
                            .font(.callout.monospaced())
                            .foregroundStyle(value.isEmpty ? WovenPalette.mutedForeground : WovenPalette.foreground)
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 8)
                    .accessibilityElement(children: .combine)
                    .folderRow()
                }
            }
            .folderList()
            .mobilePageSurface()
            .navigationTitle("Row \(row.number.formatted())")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
    }
}
