/// Only a comparison with a published release can confirm that software is current.
enum UpdateCheck: Hashable, Sendable {
    case notChecked, checking, unavailable, current, available
    /// A newer release is out, which the person installs by hand.
    case manual

    init(checked: Bool, installed: String?, latest: String?, updateAvailable: Bool, canUpdate: Bool = true) {
        if !checked { self = .notChecked }
        else if installed?.isEmpty != false || latest?.isEmpty != false { self = .unavailable }
        else { self = !updateAvailable ? .current : canUpdate ? .available : .manual }
    }

    /// The newest release found in a check, and the installation it was looked up for. It says
    /// nothing of another one: a CLI that Homebrew, npm or its own installer now owns instead, or
    /// that follows another channel, has to be checked again.
    struct Release<Installation: Hashable & Sendable>: Hashable, Sendable {
        /// Nil when the check could not find one.
        var version: String?
        /// Nil when the machine named none.
        var installation: Installation?

        func covers(_ other: Installation?) -> Bool { installation == other }
    }

    static func canReuse(age: Double?, unavailable: Bool) -> Bool {
        guard let age, !unavailable else { return false }
        return (0..<30).contains(age)
    }

    /// Only an install can change a machine's inventory while a read is in progress.
    static func preservingInstalls<Status: Equatable, Kind: Equatable>(
        in reported: [Status], before: [Status], now: [Status], by kind: KeyPath<Status, Kind>
    ) -> [Status] {
        var result = reported
        for installed in now where !before.contains(installed) {
            result.removeAll { $0[keyPath: kind] == installed[keyPath: kind] }
            result.append(installed)
        }
        return result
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
        if checks.contains(.manual) { return .manual }
        if checks.isEmpty || checks.contains(.notChecked) { return .notChecked }
        return .current
    }
}
