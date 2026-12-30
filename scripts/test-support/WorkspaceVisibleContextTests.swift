import Foundation
import WovenProtocol

/// The composer's "shared on send" counts what the message carries, in chats and channels.
@main
struct WorkspaceVisibleContextTests {
    static func main() throws {
        func artifact(_ id: Int, active: Bool = false) -> WorkspaceVisibleContext.Artifact {
            .init(id: "note-\(id)", title: "Note \(id)", revision: "", active: active, kind: nil)
        }
        func tab(_ id: Int, padding: Int = 0, active: Bool = false) -> WorkspaceVisibleContext.BrowserTab? {
            .init(title: "Tab", url: "https://example.com/\(id)?" + String(repeating: "x", count: padding), active: active)
        }
        /// The counts in the message itself.
        func sent(_ context: WorkspaceVisibleContext) throws -> (artifacts: Int, tabs: [WorkspaceVisibleContext.BrowserTab]) {
            let json = context.promptContext!.split(separator: "\n").last!
            let decoded = try JSONDecoder().decode(WorkspaceVisibleContext.self, from: Data(json.utf8))
            return (decoded.artifacts.count, decoded.browserTabs)
        }

        let one = WorkspaceVisibleContext(artifacts: [artifact(1)], browserTabs: [tab(1)!])
        precondition(one.sharedLabel == "1 open note or app · 1 browser URL")
        let two = WorkspaceVisibleContext(artifacts: [artifact(1), artifact(2)], browserTabs: [])
        precondition(two.sharedLabel == "2 open notes and apps")

        // Nothing is said when nothing is sent: a blank tab has no web address to share.
        precondition(WorkspaceVisibleContext.BrowserTab(title: "New tab", url: "about:blank", active: true) == nil)
        let none = WorkspaceVisibleContext(artifacts: [], browserTabs: [])
        precondition(none.sharedLabel == nil && none.promptContext == nil)

        // Tabs that do not fit in the message are not counted, and the selected one stays.
        let full = WorkspaceVisibleContext(artifacts: [artifact(1)], browserTabs: (1...6).map { tab($0, padding: 900, active: $0 == 6)! })
        precondition(full.promptContext!.utf16.count <= SendTurn.maximumContextLength)
        let carried = try sent(full)
        precondition(carried.artifacts == 1 && (1..<6).contains(carried.tabs.count) && carried.tabs.contains(where: \.active))
        precondition(full.sharedLabel == "1 open note or app · \(carried.tabs.count) browser URL\(carried.tabs.count == 1 ? "" : "s")")
        print("Shared on send tests passed.")
    }
}
