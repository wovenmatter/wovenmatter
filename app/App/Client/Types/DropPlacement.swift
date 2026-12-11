import Foundation

/// Where a drop lands on the row under the pointer.
enum DropPlacement: Sendable {
    case before
    case into
    case after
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
