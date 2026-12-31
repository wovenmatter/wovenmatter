import SwiftUI

/// A channel's icon choices in a popover: a search field over a grid of the
/// Lucide icons in `ChannelIcon.all`. Choosing one, or Return for the first
/// match, applies it and leaves the picker open to try others; clicking
/// outside it closes it.
struct ChannelIconPicker: View {
    let channelName: String
    /// The channel's icon; nil when it has none and shows `bot`.
    let selected: String?
    let onChoose: (String) -> Void
    @State private var query = ""
    @FocusState private var searchFocused: Bool

    private static let columns = 9
    private static let cell: CGFloat = 32
    private static let spacing: CGFloat = 4

    var body: some View {
        let shown = ChannelIcon.choices(matching: query)
        let current = ChannelIcon.choice(selected).name
        VStack(alignment: .leading, spacing: 12) {
            Text("Icon for \(channelName)")
                .font(.system(size: 14, weight: .semibold))
                .lineLimit(1)
            WovenSearchField(text: $query, prompt: "Search icons", focus: $searchFocused)
                .onSubmit { if let first = shown.first { onChoose(first.name) } }
            ScrollView {
                if shown.isEmpty {
                    Text("No icons match")
                        .font(.system(size: 12))
                        .foregroundStyle(WovenPalette.mutedForeground)
                        .frame(maxWidth: .infinity, minHeight: 80)
                } else {
                    LazyVGrid(columns: Array(repeating: GridItem(.fixed(Self.cell), spacing: Self.spacing), count: Self.columns),
                              spacing: Self.spacing) {
                        ForEach(shown) { choice in
                            ChannelIconCell(choice: choice, selected: choice.name == current) { onChoose(choice.name) }
                        }
                    }
                }
            }
            // A visible scroll bar takes width from the grid and shifts the picker when a search
            // needs none. Half of the next row shows there is more instead.
            .scrollIndicators(.never)
            .frame(height: 7.5 * Self.cell + 7 * Self.spacing)
        }
        .padding(16)
        .frame(width: CGFloat(Self.columns) * (Self.cell + Self.spacing) - Self.spacing + 32)
        .task { searchFocused = true }
    }
}

private struct ChannelIconCell: View {
    @Environment(\.wovenTheme) private var theme
    let choice: ChannelIcon.Choice
    let selected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            LucideIcon(glyph: choice.glyph, size: 16)
                .foregroundStyle(WovenPalette.foreground)
                .frame(width: 32, height: 32)
                .background(selected ? theme.palette.themeSoft : .clear)
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                .contentShape(Rectangle())
        }
        .buttonStyle(WovenIconButtonStyle())
        .help(choice.label)
        .accessibilityLabel(choice.label)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}
