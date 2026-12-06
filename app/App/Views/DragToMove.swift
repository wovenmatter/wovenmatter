import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// Something the person can drag to a new place. A drop makes the same move as
/// the item's Move up, Move down or Move to menu.
enum MovableItem: Codable, Hashable, Sendable {
    case note(String)
    case folder(String)
    /// A remote workspace's heading, by its machine.
    case workspace(String)
    case botGroup(String)
    case bot(String)
    case pageComponent(page: String, id: String)

    fileprivate var payload: Data { (try? JSONEncoder().encode(DragPayload(process: DragPayload.thisProcess, item: self))) ?? Data() }
}

/// Where a drop lands on the row under the pointer.
enum DropPlacement: Sendable {
    case before
    case into
    case after
}

/// The places a target offers for one dragged item.
enum DropZones: Sendable {
    /// Above or below the target, for reordering.
    case reorder
    /// Onto the target, for moving into it.
    case into
    /// Above, onto, or below: the middle half moves into it.
    case reorderOrInto

    func placement(at y: CGFloat, height: CGFloat) -> DropPlacement {
        let fraction = height > 0 ? y / height : 0.5
        switch self {
        case .reorder: return fraction < 0.5 ? .before : .after
        case .into: return .into
        case .reorderOrInto: return fraction < 0.25 ? .before : fraction > 0.75 ? .after : .into
        }
    }
}

extension UTType {
    /// Only this app's own views accept it, so a row dropped on a text field types nothing.
    static let wovenMatterMovableItem = UTType(exportedAs: "com.wovenmatter.movable-item")
}

private struct DragPayload: Codable {
    static let thisProcess = ProcessInfo.processInfo.processIdentifier
    let process: Int32
    let item: MovableItem
}

/// The drag in progress. Targets read it to say whether they accept the drag and
/// to draw where it would land; the pasteboard's copy confirms the drop came from it.
@MainActor
private enum DragSession {
    static var item: MovableItem?
}

extension Array where Element: Equatable {
    /// The list after moving `element` to the other side of `target`'s place, or nil
    /// when either is missing or nothing would change.
    func moving(_ element: Element, to target: Element, _ placement: DropPlacement) -> [Element]? {
        guard element != target, contains(element), contains(target), placement != .into else { return nil }
        var result = self
        result.removeAll { $0 == element }
        guard let index = result.firstIndex(of: target) else { return nil }
        result.insert(element, at: placement == .before ? index : index + 1)
        return result == self ? nil : result
    }
}

extension View {
    /// Lets the person drag this view to move `item`.
    func movable(_ item: MovableItem) -> some View {
        onDrag {
            DragSession.item = item
            let provider = NSItemProvider()
            let payload = item.payload
            provider.registerDataRepresentation(
                forTypeIdentifier: UTType.wovenMatterMovableItem.identifier, visibility: .ownProcess
            ) { completion in
                completion(payload, nil)
                return nil
            }
            return provider
        }
    }

    /// Accepts the dragged items `zones` returns places for, and shows where each would land.
    func moveDropTarget(
        cornerRadius: CGFloat = 8,
        zones: @escaping @MainActor (MovableItem) -> DropZones?,
        perform: @escaping @MainActor (MovableItem, DropPlacement) -> Void
    ) -> some View {
        modifier(MoveDropTarget(cornerRadius: cornerRadius, zones: zones, perform: perform))
    }
}

private struct MoveDropTarget: ViewModifier {
    @Environment(\.wovenTheme) private var theme
    let cornerRadius: CGFloat
    let zones: @MainActor (MovableItem) -> DropZones?
    let perform: @MainActor (MovableItem, DropPlacement) -> Void
    @State private var height: CGFloat = 0
    @State private var placement: DropPlacement?

    func body(content: Content) -> some View {
        content
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height = $0 }
            .onDrop(of: [.wovenMatterMovableItem], delegate: Delegate(
                height: height, zones: zones, perform: perform, placement: $placement
            ))
            .overlay(alignment: placement == .after ? .bottom : .top) {
                switch placement {
                case .before, .after:
                    Capsule()
                        .fill(WovenPalette.primary)
                        .frame(height: 2)
                        .offset(y: placement == .before ? -1 : 1)
                        .allowsHitTesting(false)
                case .into:
                    RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                        .fill(theme.palette.themeSoft)
                        .strokeBorder(theme.palette.themeRing, lineWidth: 1.5)
                        .allowsHitTesting(false)
                case nil:
                    EmptyView()
                }
            }
    }

    private struct Delegate: DropDelegate {
        let height: CGFloat
        let zones: @MainActor (MovableItem) -> DropZones?
        let perform: @MainActor (MovableItem, DropPlacement) -> Void
        @Binding var placement: DropPlacement?

        private func target(_ info: DropInfo) -> (MovableItem, DropPlacement)? {
            guard let item = DragSession.item, let zones = zones(item) else { return nil }
            return (item, zones.placement(at: info.location.y, height: height))
        }

        func validateDrop(info: DropInfo) -> Bool { target(info) != nil }

        func dropEntered(info: DropInfo) { placement = target(info)?.1 }

        func dropUpdated(info: DropInfo) -> DropProposal? {
            let next = target(info)?.1
            if placement != next { placement = next }
            return next == nil ? DropProposal(operation: .forbidden) : DropProposal(operation: .move)
        }

        func dropExited(info: DropInfo) { placement = nil }

        func performDrop(info: DropInfo) -> Bool {
            placement = nil
            guard let (item, placement) = target(info),
                  let provider = info.itemProviders(for: [.wovenMatterMovableItem]).first else { return false }
            DragSession.item = nil
            let expected = item.payload
            let perform = perform
            // A drag left over from another copy of the app must not move anything here.
            _ = provider.loadDataRepresentation(forTypeIdentifier: UTType.wovenMatterMovableItem.identifier) { data, _ in
                guard data == expected else { return }
                Task { @MainActor in perform(item, placement) }
            }
            return true
        }
    }
}
