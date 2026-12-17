/// Only a comparison with a published release can confirm that software is current.
enum UpdateCheck: Hashable, Sendable {
    case notChecked, checking, unavailable, current, available

    init(checked: Bool, installed: String?, latest: String?, updateAvailable: Bool) {
        if !checked { self = .notChecked }
        else if installed?.isEmpty != false || latest?.isEmpty != false { self = .unavailable }
        else { self = updateAvailable ? .available : .current }
    }

    /// A known update stays actionable even if another check failed.
    static func summary(_ checks: [Self]) -> Self {
        if checks.contains(.available) { return .available }
        if checks.contains(.checking) { return .checking }
        if checks.contains(.unavailable) { return .unavailable }
        if checks.isEmpty || checks.contains(.notChecked) { return .notChecked }
        return .current
    }
}
