import Foundation

// Other models named by ConversationPresentation.
enum AgentRuntimeKind {}
enum AgentMessageAttachmentKind: Hashable {}
enum WorkspaceSessionDeliveryKind: Hashable {}

@main @MainActor private enum ConversationWorkTimelineTests {
    typealias Activity = AgentRunActivity
    typealias Record = WorkspaceRunActivityRecord

    static func main() async throws {
        oversizedTurn()
        visibility()
        try headings()
        labels()
        try await anchors()
        print("Work timeline tests passed")
    }

    static func records(_ activities: [Activity]) -> [Record] {
        activities.enumerated().map { index, activity in
            Record(id: activity.id, runID: "run", conversationID: "chat", activity: activity,
                   createdAt: "", sequence: Int64(index))
        }
    }

    // Compare reuse directly, without a wall-clock threshold or a large allocation.
    static func sharesTimeline(_ a: AssistantTurnDisplay, _ b: AssistantTurnDisplay) -> Bool {
        a.timeline.entries.withUnsafeBufferPointer { left in
            b.timeline.entries.withUnsafeBufferPointer { right in left.baseAddress == right.baseAddress }
        }
    }

    static func oversizedTurn() {
        let visible = AssistantTurnDisplays.VisibleTurn()
        func show(_ rows: [Record], folded: Bool, row: AssistantTurnDisplays.VisibleTurn? = nil) -> AssistantTurnDisplay {
            AssistantTurnDisplays.display(sessionID: "chat", messageID: "message", content: "Investigating",
                isStreaming: false, keepsLatestNote: folded, records: rows, visible: row)
        }
        let title = "python3 - <<'END'\n" + String(repeating: "# long script\n", count: 1_300) + "END"
        let note = Activity(id: "note", kind: .assistant, content: "Investigating", assistantMessageID: "message")
        let calls = (0..<1024).map { i in
            Activity(id: "call\(i)", kind: .tool, title: title, toolName: "execute", detailsAvailable: true)
        }
        precondition(calls.count * title.utf8.count > AssistantTurnDisplays.sessionGenerationBytes)
        let abridged = records([note] + calls)
        let folded = show(abridged, folded: true, row: visible)
        precondition(folded.holdsNote && folded.reply == "Investigating")
        precondition(sharesTimeline(folded, show(abridged, folded: true, row: visible)))
        precondition(!sharesTimeline(folded, show(abridged, folded: true)))
        let open = show(abridged, folded: false, row: visible)
        precondition(open.commentaryIDs == ["note"] && !open.hasResponseText)
        let full = calls.map { Activity(id: $0.id, kind: .tool, title: title, toolName: "execute",
                                        rawInputJSON: "{}", rawOutputJSON: "result") }
        let rows = records([note] + full)
        let whole = show(rows, folded: false, row: visible)
        precondition(!sharesTimeline(open, whole))
        precondition(sharesTimeline(whole, show(rows, folded: false, row: visible)))
        let appended = show(rows + [Record(id: "new", runID: "run", conversationID: "chat",
            activity: Activity(id: "new", kind: .tool, status: "running"), createdAt: "", sequence: 2000)],
            folded: false, row: visible)
        guard case .group(let group) = appended.timeline.entries.last?.content else { preconditionFailure() }
        precondition(group.activities.map(\.id) == calls.map(\.id) + ["new"])
        precondition(group.activities.first?.rawOutputJSON == "result")
        precondition(group.activeActivityIDs == ["new"])
    }

    static func visibility() {
        let handback = Activity(id: "return", kind: .tool, title: "  SubagentHandback\n", toolName: "other")
        let failed = Activity(id: "failed", kind: .tool, status: "failed", toolName: "SubagentHandback")
        let checklist = Activity(id: "check", kind: .tool, title: "UPDATE_PLAN")
        let thought = Activity(id: "thought", kind: .thought, content: "This starts a phase.")
        let script = Activity(id: "script", kind: .tool, title: "SubagentHandback  extra", toolName: "execute")
        precondition(!checklist.workTimelineHidesChecklistTool(hasChecklist: false))
        let entries = ConversationWorkTimeline.entries(for: [handback, failed, checklist, thought, script], hasChecklist: true)
        precondition(entries.map(\.id) == ["group:failed", "activity:thought", "group:script"])
        guard case .group(let first) = entries[0].content else { preconditionFailure() }
        precondition(first.hasFailure)
        precondition(script.workTimelineToolIdentity == "execute")
    }

    static func headings() throws {
        let cache = ConversationWorkHeadings()
        func read(_ file: String, output: String = "") -> Activity {
            Activity(id: "read", kind: .tool, toolName: "read", rawInputJSON: #"{"path":"\#(file)"}"#,
                     rawOutputJSON: output).workTimelineLabelInput
        }
        let other = Activity(id: "again", kind: .tool, toolName: "read", rawInputJSON: #"{"path":"a"}"#)
        let inputs = [read("a"), other]
        let heading = ConversationWorkGroup.heading(for: inputs) {}
        precondition(heading.summary == "Read 1 file" && heading.action == .read)
        cache.keep(heading, for: "group", tools: inputs)
        precondition(cache.heading("group", tools: [read("a", output: "more"), other]) == heading)
        let corrected = [read("b"), other]
        precondition(cache.heading("group", tools: corrected) == nil)
        precondition(ConversationWorkGroup.heading(for: corrected) {}.summary == "Read 2 files")
        let directory = [read("a", output: "Read directory a, entries"), other]
        precondition(cache.heading("group", tools: directory) == nil)
        precondition(ConversationWorkGroup.heading(for: directory) {}.action == nil)
        cache.retain(["different"])
        precondition(cache.heading("group", tools: inputs) == nil)
        var visited = 0
        do {
            _ = try ConversationWorkGroup.heading(for: inputs) { visited += 1; throw CancellationError() }
            preconditionFailure("Cancelled work returned a heading")
        } catch is CancellationError { precondition(visited == 1) }
    }

    static func labels() {
        func label(_ title: String) -> ConversationToolLabel {
            let tool = Activity(id: "shell", kind: .tool, title: title, toolName: "execute")
            return ConversationToolLabel(tool.workTimelineLabelInput, active: false, folder: "/project")
        }
        let script = label("python3 - <<'PY'\nprint(1)\nPY")
        precondition(!script.isCommand && script.text == "Ran a Python script")
        let command = label("curl --password example-value https://example.com")
        precondition(command.isCommand && !command.text.contains("example-value"))
        let file = label("cat /project/file.txt")
        precondition(!file.isCommand && file.text == "Read file.txt")
    }

    static func anchors() async throws {
        let first = Activity(id: "anchor", kind: .tool, toolName: "other")
        let brief = Activity(id: "path", kind: .tool, toolName: "read", detailsAvailable: true)
        let late = Activity(id: "path", kind: .tool, toolName: "read", rawInputJSON: #"{"path":"/one/two/three/file.txt"}"#)
        let later = Activity(id: "later", kind: .tool, toolName: "read", rawInputJSON: #"{"path":"/a/b/c/file.txt"}"#)
        let incomplete = ConversationWorkAnchor([first, brief, later])!
        let pending = try await incomplete.resolve(after: nil)
        precondition(pending == nil)
        let complete = ConversationWorkAnchor([first, late, later])!
        let decision = try await complete.resolve(after: incomplete)
        precondition(decision?.folder == "/one/two/three")
        precondition(ConversationWorkAnchor([first, later])?.decided == decision)
    }
}
