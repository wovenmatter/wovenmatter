import SwiftUI

/// The pinned rows just above and below a pinned row in the list it shows in,
/// whose places it can move into.
struct PinnedNeighbors: Hashable {
    var above: String?
    var below: String?

    init(_ id: String, in ids: [String]) {
        let index = ids.firstIndex(of: id)
        above = index.flatMap { ids.indices.contains($0 - 1) ? ids[$0 - 1] : nil }
        below = index.flatMap { ids.indices.contains($0 + 1) ? ids[$0 + 1] : nil }
    }
}

/// Move up and Move down for a pinned row, into a neighbour's place.
struct PinnedMoveButtons: View {
    let neighbors: PinnedNeighbors
    let onMove: (String) -> Void

    var body: some View {
        Button("Move up") { if let above = neighbors.above { onMove(above) } }
            .disabled(neighbors.above == nil)
        Button("Move down") { if let below = neighbors.below { onMove(below) } }
            .disabled(neighbors.below == nil)
    }
}

/// A row's pin where it is listed: a chat's in its project, or a chat's or channel
/// chat's in the Inbox, which is another.
struct RowPin {
    let isPinned: Bool
    /// Set where the row shows among the pinned ones, which it can move among.
    var neighbors: PinnedNeighbors? = nil
    let setPinned: (Bool) -> Void
    /// Into the place of the pinned row with this id.
    let move: (String) -> Void
}

/// Pin or Unpin, and Move up and Move down for a pinned row that can move.
struct PinMenuButtons: View {
    let isPinned: Bool
    let neighbors: PinnedNeighbors?
    let onSetPinned: (Bool) -> Void
    let onMove: (String) -> Void

    var body: some View {
        Button(isPinned ? "Unpin" : "Pin") { onSetPinned(!isPinned) }
        if isPinned, let neighbors {
            PinnedMoveButtons(neighbors: neighbors, onMove: onMove)
        }
    }
}
