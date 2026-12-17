/// Only a comparison with a published release can confirm that software is current.
enum UpdateCheck: Hashable, Sendable {
    case notChecked, checking, unavailable, current, available

    init(checked: Bool, installed: String?, latest: String?, updateAvailable: Bool) {
        if !checked { self = .notChecked }
        else if installed?.isEmpty != false || latest?.isEmpty != false { self = .unavailable }
        else { self = updateAvailable ? .available : .current }
    }

    /// A successful inventory can find nothing to update. A missing inventory cannot say that.
    static func harnesses(_ checks: [Self]?, checking: Bool, checked: Bool, unavailable: Bool) -> Self {
        if checking { return .checking }
        if unavailable { return .unavailable }
        guard let checks else { return .notChecked }
        if checks.isEmpty { return checked ? .current : .notChecked }
        return summary(checks)
    }

    /// A bulk update waits for every check it covers. Once they finish, a failed
    /// lookup does not block known updates.
    static func summary(_ checks: [Self]) -> Self {
        if checks.contains(.checking) { return .checking }
        if checks.contains(.available) { return .available }
        if checks.contains(.unavailable) { return .unavailable }
        if checks.isEmpty || checks.contains(.notChecked) { return .notChecked }
        return .current
    }
}
