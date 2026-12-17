/// An inventory alone, a missing version and a failed registry lookup all used
/// to produce the same green status as a successful comparison.
@main
struct UpdateCheckTests {
    static func main() {
        let inventory = UpdateCheck(checked: false, installed: "1.0", latest: nil, updateAvailable: false)
        let failed = UpdateCheck(checked: true, installed: "1.0", latest: nil, updateAvailable: false)
        let unknown = UpdateCheck(checked: true, installed: nil, latest: "1.0", updateAvailable: false)
        let current = UpdateCheck(checked: true, installed: "1.0", latest: "1.0", updateAvailable: false)
        let newer = UpdateCheck(checked: true, installed: "1.0", latest: "1.1", updateAvailable: true)
        precondition(inventory == .notChecked && failed == .unavailable && unknown == .unavailable)
        precondition(current == .current && newer == .available)
        precondition(UpdateCheck.summary([]) == .notChecked)
        precondition(UpdateCheck.summary([current, inventory]) == .notChecked)
        precondition(UpdateCheck.summary([current, .checking]) == .checking)
        precondition(UpdateCheck.summary([current, failed]) == .unavailable)
        precondition(UpdateCheck.summary([current, failed, newer]) == .available)
        precondition(UpdateCheck.summary([current, current]) == .current)
        print("Update status checks passed")
    }
}
