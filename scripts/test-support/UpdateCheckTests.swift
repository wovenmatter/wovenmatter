/// An inventory alone, a missing version and a failed registry lookup all used
/// to produce the same green status as a successful comparison.
@main
struct UpdateCheckTests {
    static func main() {
        let inventory = UpdateCheck(checked: false, installed: "1.0", latest: nil, updateAvailable: false, canUpdate: true)
        let failed = UpdateCheck(checked: true, installed: "1.0", latest: nil, updateAvailable: false, canUpdate: true)
        let unknown = UpdateCheck(checked: true, installed: nil, latest: "1.0", updateAvailable: false, canUpdate: true)
        let current = UpdateCheck(checked: true, installed: "1.0", latest: "1.0", updateAvailable: false, canUpdate: true)
        let newer = UpdateCheck(checked: true, installed: "1.0", latest: "1.1", updateAvailable: true, canUpdate: true)
        precondition(inventory == .notChecked && failed == .unavailable && unknown == .unavailable)
        precondition(current == .current && newer == .available)
        // A newer release Woven Matter can't install is never offered as an update, nor called current.
        let byHand = UpdateCheck(checked: true, installed: "1.0", latest: "1.1", updateAvailable: true, canUpdate: false)
        precondition(byHand == .manual)
        precondition(UpdateCheck(checked: true, installed: "1.1", latest: "1.1", updateAvailable: false, canUpdate: false) == .current)
        precondition(UpdateCheck.summary([current, byHand]) == .manual)
        precondition(UpdateCheck.summary([byHand, newer]) == .available)
        precondition(UpdateCheck.summary([byHand, failed]) == .unavailable)
        precondition(UpdateCheck.summary([]) == .notChecked)
        precondition(UpdateCheck.harnesses(nil, checking: false, checked: false, unavailable: false) == .notChecked)
        precondition(UpdateCheck.harnesses([], checking: false, checked: false, unavailable: false) == .notChecked)
        precondition(UpdateCheck.harnesses([], checking: false, checked: true, unavailable: false) == .current)
        precondition(UpdateCheck.harnesses([], checking: true, checked: true, unavailable: false) == .checking)
        precondition(UpdateCheck.harnesses([], checking: false, checked: true, unavailable: true) == .unavailable)
        precondition(UpdateCheck.harnesses([current], checking: false, checked: true, unavailable: true) == .unavailable)
        precondition(UpdateCheck.summary([current, inventory]) == .notChecked)
        precondition(UpdateCheck.summary([current, .checking]) == .checking)
        let inFlight = UpdateCheck.harnesses([newer], checking: true, checked: true, unavailable: false)
        precondition(UpdateCheck.summary([newer, inFlight]) == .checking)
        precondition(UpdateCheck.summary([newer, .summary([current, inFlight])]) == .checking)
        precondition(UpdateCheck.summary([current, failed]) == .unavailable)
        precondition(UpdateCheck.summary([current, failed, newer]) == .available)
        precondition(UpdateCheck.summary([current, current]) == .current)
        precondition(!UpdateCheck.canReuse(age: nil, unavailable: false))
        precondition(UpdateCheck.canReuse(age: 29, unavailable: false))
        precondition(!UpdateCheck.canReuse(age: 30, unavailable: false))
        precondition(!UpdateCheck.canReuse(age: 10, unavailable: true))

        // A release found for one installation is no update of the one that took its place.
        struct Installation: Hashable { var owner: String, path: String, channel: String? }
        let vendor = Installation(owner: "vendor", path: "/bin/claude", channel: "latest")
        let found = UpdateCheck.Release(version: "1.1", installation: vendor)
        precondition(found.covers(vendor))
        for other in [Installation(owner: "npm", path: "/bin/claude", channel: "latest"),
                      Installation(owner: "vendor", path: "/opt/bin/claude", channel: "latest"),
                      Installation(owner: "vendor", path: "/bin/claude", channel: "stable")] {
            precondition(!found.covers(other))
        }
        precondition(!found.covers(nil) && UpdateCheck.Release<Installation>(version: "1.1", installation: nil).covers(nil))

        struct Status: Equatable { let kind: String, version: String }
        let old = Status(kind: "codex", version: "1.0")
        let installed = Status(kind: "codex", version: "1.1")
        let other = Status(kind: "claude", version: "1.2")
        let merged = UpdateCheck.preservingInstalls(in: [old, other], before: [old], now: [installed], by: \.kind)
        precondition(merged == [other, installed])
        precondition(UpdateCheck.preservingInstalls(in: [installed], before: [old], now: [old], by: \.kind) == [installed])
        print("Update status checks passed")
    }
}
