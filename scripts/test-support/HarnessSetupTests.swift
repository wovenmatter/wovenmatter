/// Stands in for the app's harness kinds, which need its other types.
enum AgentRuntimeKind { case codex, claudeCode, grokBuild, opencode }

/// Setup offers a CLI that is missing, and nothing for one that only lacks its
/// adapter: the adapter comes with Woven Matter.
@main
struct HarnessSetupTests {
    static func main() {
        func offers(installed: Bool = false, needsAdapter: Bool = false, unavailable: Bool = false) -> Bool {
            HarnessSetupPresentation.offersInstall(installed: installed, needsAdapter: needsAdapter, unavailable: unavailable)
        }
        precondition(offers())
        precondition(!offers(needsAdapter: true))
        precondition(!offers(installed: true))
        precondition(!offers(unavailable: true))
        print("Harness setup checks passed")
    }
}
