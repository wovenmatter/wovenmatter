import Foundation
import WovenProtocol

/// The composer's "shared on send" counts what the message carries, in chats and channels.
@main
struct WorkspaceVisibleContextTests {
    static func checkArtifactArrivals() throws {
        let started = Date(timeIntervalSince1970: 1000)
        func item(_ id: String, _ kind: NoteArtifactKind, _ chat: String?) -> Artifact {
            Artifact(id: id, kind: kind, title: id, projectID: nil, pinOrder: 0, trashed: false,
                     createdAt: Date(), updatedAt: Date(), stamp: id, preview: "", creatorChat: chat)
        }
        var arrivals = ArtifactArrivals(started: started), strips = ChatAssetStrips()
        let building = ChatAssetStrips.Owner.chat("building"), browsing = ChatAssetStrips.Owner.chat("browsing")
        let old = item("old", .note, "building"), note = item("note", .note, "building")
        let app = item("app", .html, "building"), manual = item("manual", .note, nil)
        precondition(arrivals.newTabs(in: [old]).isEmpty)
        var restored = item("restored", .note, "building"), backlog = item("backlog", .html, "building")
        restored.createdAt = started.addingTimeInterval(-1)
        backlog.createdAt = started.addingTimeInterval(-500)
        precondition(arrivals.newTabs(in: [restored, backlog]).isEmpty)
        strips.current = building
        let requested = strips.current
        strips.current = browsing
        try strips[browsing].open(.browser(UUID()))
        let google = strips[browsing]
        for tab in arrivals.newTabs(in: [app, manual, note, old]) {
            try strips.openNote(tab.id, for: .chat(tab.chat), automatic: true)
        }
        precondition(strips[building].noteIDs == [note.id, app.id])
        precondition(strips[building].isPresented && strips[building].selectedNoteID == app.id)
        try strips.openNote(manual.id, for: requested)
        precondition(strips.current == browsing && strips[browsing] == google)
        precondition(strips[building].selectedNoteID == manual.id)
        strips.current = building
        try strips.openNote("later", for: building, automatic: true)
        precondition(strips[building].selectedNoteID == manual.id && strips[building].noteIDs.contains("later"))
        strips[building].close(.note(app.id))
        precondition(arrivals.newTabs(in: [old, note]).isEmpty)
        precondition(arrivals.newTabs(in: [app, old, note]).isEmpty)
        try strips.openNote(note.id, for: .draft)
        _ = strips.startChat("sent")
        precondition(strips[.chat("sent")].selectedNoteID == note.id && strips[.draft].tabs.isEmpty)
    }

    static func checkAccess() {
        typealias Owner = ChatAssetStrips.Owner
        let outside = Owner(caller: nil)
        precondition(outside == .outside && outside != .unassigned && outside != .draft)
        precondition(Owner(savedSession: outside.sessionID) == outside)
        let channel = ToolCaller(machineID: "m", channelID: "c", channelConversation: .init(id: 12))
        var thread = channel
        thread.channelConversation = .init(id: 14, threadTitle: "Thread")
        precondition(channel.assetOwner == BrowserTab.channelOwner("c", thread: nil))
        precondition(thread.assetOwner == BrowserTab.channelOwner("c", thread: 14))
        var access = AutomationAccess()
        let a = AutomationAccess.Target.browser(.chat("a")), b = AutomationAccess.Target.browser(.chat("b"))
        precondition(access.begin(a) && !access.begin(a) && access.begin(b))
        access.end(a)
        precondition(!access.begin(.computer))
        access.end(b)
        precondition(access.begin(.computer) && !access.begin(.browser(outside)))
        access.end(.computer)
        precondition(access.begin(.browser(outside)))
    }

    static func checkChatStrips() throws {
        var strips = ChatAssetStrips()
        let first = ChatAssetStrips.Owner.chat("first"), second = ChatAssetStrips.Owner.chat("second")
        let a = UUID(), b = UUID(), c = UUID()
        strips.current = first
        try strips[first].open(.browser(a))
        try strips[first].open(.browser(b))
        try strips[first].open(.note("note"))
        let original = strips[first]
        strips.current = second
        precondition(strips[strips.current] == WorkspaceAssetTabs())
        try strips[second].open(.browser(c))
        strips[second].hide()
        precondition(strips[first] == original && strips.owner(of: c) == second)
        strips[first].select(.browser(a))
        precondition(!strips[strips.current].isPresented && strips[second].browserIDs == [c])
        strips.current = first
        precondition(strips[first].isPresented && strips[first].selected == .browser(a))
        precondition(strips[first].tabs == original.tabs)
        strips.removeEverywhere(.browser(c))
        precondition(strips[second].tabs.isEmpty && strips[first].browserIDs == [a, b])

        // A file requested from the first chat finishes after switching.
        let previewOwner = strips.current
        strips.current = second
        try strips[previewOwner].open(.document("report"))
        precondition(strips[first].selected == .document("report") && strips[second].tabs.isEmpty)
        try strips[second].open(.document("report"))
        strips[second].close(.document("report"))
        precondition(strips.contains(.document("report")))
        strips.current = first

        let old = UUID(), draft = UUID(), early = UUID()
        strips.restore(old, to: .unassigned)
        strips.restore(old, to: second)
        precondition(strips[.unassigned].tabs.isEmpty && !strips[second].isPresented)
        try strips[.draft].open(.browser(draft))
        try strips[.draft].open(.note("note"))
        try strips[.chat("new")].open(.browser(early))
        let moved = strips.startChat("new")
        precondition(moved == [draft] && strips[.draft].tabs.isEmpty && strips.current == first)
        precondition(strips[.chat("new")].browserIDs == [draft, early])
        precondition(strips[.chat("new")].selected == .browser(early))
        strips.removeEverywhere(.note("note"))
        precondition(!strips.contains(.note("note")))
        precondition(BrowserTab.channelOwner("x", thread: nil) != BrowserTab.channelOwner("x", thread: 1))
    }

    static func main() throws {
        checkAccess()
        try checkChatStrips()
        try checkArtifactArrivals()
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
