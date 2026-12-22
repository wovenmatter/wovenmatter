import Foundation

// Other models named by ConversationPresentation.
enum AgentRuntimeKind {}
enum AgentMessageAttachmentKind: Hashable {}
enum WorkspaceSessionDeliveryKind: Hashable {}

@main @MainActor private enum ConversationWorkTimelineTests {
    typealias Activity = AgentRunActivity
    typealias Record = WorkspaceRunActivityRecord

    static func main() async throws {
        checkLiveWorkScroll()
        oversizedTurn()
        visibility()
        try headings()
        labels()
        await preparation()
        try await mountedLabels()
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
        let cache = ConversationWorkCache()
        func read(_ file: String, output: String = "") -> Activity {
            Activity(id: "read", kind: .tool, toolName: "read", rawInputJSON: #"{"path":"\#(file)"}"#,
                     rawOutputJSON: output).workTimelineLabelInput
        }
        let other = Activity(id: "again", kind: .tool, toolName: "read", rawInputJSON: #"{"path":"a"}"#)
        let inputs = [read("a"), other]
        let heading = cache.heading("group", tools: inputs)
        precondition(heading.value?.summary == "Read 1 file" && heading.value?.action == .read)
        precondition(cache.heading("group", tools: [read("a", output: "more"), other]) === heading)
        let corrected = cache.heading("group", tools: [read("b"), other])
        precondition(corrected !== heading && corrected.value?.summary == "Read 2 files")
        let directory = cache.heading("group", tools: [read("b", output: "Read directory b, entries"), other])
        precondition(directory !== corrected && directory.value?.action == nil)
        cache.retain(["different"])
        precondition(cache.heading("group", tools: inputs) !== heading)

        let skill = Activity(id: "helper", kind: .tool, toolName: "Skill", rawInputJSON: #"{"skill":"TOKEN=example-value"}"#)
        let redacted = ConversationWorkGroup.heading(for: [skill]) {}
        for text in [redacted.summary, redacted.compactSummary] {
            precondition(text.contains("…") && !text.contains("example-value"))
        }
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
        for (title, expected) in [("\u{2003}cat \n", "cat"), (" cat\tfile ", "execute"),
                                  ("one\u{a0}two", "execute"), ("\r\n   ", "execute")] {
            let tool = Activity(id: "words", kind: .tool, title: title, toolName: "execute")
            precondition(tool.workTimelineToolIdentity == expected)
        }

        let examples = [
            Activity(id: "a", kind: .tool, title: "ls dir", toolName: "execute", rawInputJSON: #"{"command":"ls dir"}"#),
            Activity(id: "b", kind: .tool, status: "failed", toolName: "edit", locations: [.init(path: "x")]),
            Activity(id: "c", kind: .tool, toolName: "read", rawInputJSON: #"{"path":"dir"}"#,
                     rawOutputJSON: "Read directory dir, entries"),
            Activity(id: "d", kind: .tool, toolName: "think", rawInputJSON: #"{"description":"Search"}"#, delegates: true),
            Activity(id: "e", kind: .tool, toolName: "other", codeCalls: [.init(id: 0, name: "render_html", status: .shownInChat)]),
            Activity(id: "f", kind: .tool, toolName: "other", questions: [.init(id: 0, title: "Color", text: "Which one?", answer: nil)]),
            Activity(id: "g", kind: .tool, toolName: "ToolSearch", rawInputJSON: #"{"query":"select:mcp__woven__render_html"}"#),
            Activity(id: "h", kind: .tool, toolName: "other", changes: [.init(path: "notes", newText: "addition")]),
        ]
        for example in examples {
            for active in [true, false] {
                let expected = ConversationToolLabel(example, active: active, folder: "/project")
                precondition(ConversationToolLabel(example.workTimelineLabelInput, active: active, folder: "/project") == expected)
            }
        }
        let whole = ConversationWorkGroup.heading(for: examples) {}
        precondition(ConversationWorkGroup.heading(for: examples.map(\.workTimelineLabelInput)) {} == whole)
    }

    static func preparation() async {
        let cache = ConversationWorkCache()
        let script = "python3 - <<'END'\n" + String(repeating: "# line\n", count: 1000) + "END"
        let tool = Activity(id: "heavy", kind: .tool, title: script, toolName: "execute")
        let label = cache.label(tool, active: true, folder: nil)
        precondition(label.value == nil)
        let cancelled = Task { await label.prepare() }
        cancelled.cancel()
        await cancelled.value
        precondition(label.value == nil)
        let finished = cache.label(tool, active: false, folder: nil)
        await label.prepare()
        precondition(label.value?.text == "Running a Python script")
        precondition(cache.label(tool, active: false, folder: nil) === finished)
        precondition(finished.value == nil)
        await finished.prepare()
        precondition(finished.value?.text == "Ran a Python script")
        let running = Activity(id: tool.id, kind: .tool, title: script, status: "running", toolName: "execute")
        let updating = cache.label(running, active: true, folder: "/project")
        precondition(updating !== finished && updating.value == finished.value)
        await updating.prepare()
        precondition(updating.value?.text == "Running a Python script")
        let complete = cache.label(tool, active: false, folder: "/project")
        precondition(complete.value == updating.value)
        await complete.prepare()
        precondition(complete.value?.text == "Ran a Python script")
        let corrected = Activity(id: tool.id, kind: .tool, title: script + " ", toolName: "execute")
        precondition(cache.label(corrected, active: false, folder: "/project").value == nil)

        let heading = cache.heading("many", tools: [tool, tool])
        precondition(heading.value == nil)
        await heading.prepare()
        precondition(heading.value?.summary == "Ran 2 commands")
        precondition(cache.heading("many", tools: [tool, tool]) === heading)
        let failed = Activity(id: tool.id, kind: .tool, title: script, status: "failed", toolName: "execute")
        let settling = cache.heading("many", tools: [tool, failed])
        precondition(settling !== heading && settling.value == heading.value)
        await settling.prepare()
        precondition(settling.value?.summary.contains("failed") == true)
        precondition(cache.heading("many", tools: [tool, corrected]).value == nil)

        // Scrolling away after the last cancellation check should not
        // throw away a completed result for the very same input.
        let almostDone = ConversationWorkPreparation<Int, Int>(7, inline: false) { input in
            withUnsafeCurrentTask { $0?.cancel() }
            return input
        }
        let worker = Task { await almostDone.prepare() }
        await worker.value
        precondition(worker.isCancelled && almostDone.value == 7)
    }

    static func mountedLabels() async throws {
        let cache = ConversationWorkCache()
        let row = ConversationWorkCache.MountedLabel()
        let script = "python3 - <<'END'\n" + String(repeating: "# long line\n", count: 96_000) + "END"
        let raw = String(decoding: try JSONEncoder().encode(["command": script]), as: UTF8.self)
        func call(_ output: String) -> Activity {
            Activity(id: "oversized", kind: .tool, title: script, status: "running", toolName: "execute",
                     rawInputJSON: raw, rawOutputJSON: output)
        }
        let first = cache.label(call("one"), active: true, folder: nil, mounted: row)
        // This call alone exceeds the whole generation's byte budget.
        precondition(first !== cache.label(call("one"), active: true, folder: nil))
        precondition(first === cache.label(call("two"), active: true, folder: nil, mounted: row))
        await first.prepare()
        let updated = cache.label(call("three"), active: true, folder: nil, mounted: row)
        precondition(updated === first && updated.value?.text == "Running a Python script")

        // More mounted rows than both generations combined, as with VoiceOver.
        let entries = (0..<192).map { i in
            let owner = ConversationWorkCache.MountedLabel()
            let tool = Activity(id: "mounted\(i)", kind: .tool, title: "cat file", toolName: "execute")
            return (owner, tool, cache.label(tool, active: false, folder: nil, mounted: owner))
        }
        for (owner, tool, label) in entries {
            precondition(cache.label(tool, active: false, folder: nil, mounted: owner) === label)
        }
    }

    static func anchors() async throws {
        let first = Activity(id: "anchor", kind: .tool, toolName: "other")
        let brief = Activity(id: "path", kind: .tool, toolName: "read", detailsAvailable: true)
        let late = Activity(id: "path", kind: .tool, toolName: "read", rawInputJSON: #"{"path":"/one/two/three/file.txt"}"#)
        let later = Activity(id: "later", kind: .tool, toolName: "read", rawInputJSON: #"{"path":"/a/b/c/file.txt"}"#)
        let incomplete = ConversationWorkAnchor([first, brief, later])!
        let search = ConversationWorkAnchor.Search()
        let pending = try await incomplete.resolve(using: search)
        precondition(pending == nil)
        let complete = ConversationWorkAnchor([first, late, later])!
        let decision = try await complete.resolve(using: search)
        precondition(decision?.folder == "/one/two/three")
        precondition(ConversationWorkAnchor([first, later])?.decided == decision)

        let relative = Activity(id: "relative", kind: .tool, toolName: "read", rawInputJSON: #"{"path":"file"}"#)
        let noFolder = ConversationWorkAnchor([relative, later])!
        precondition(noFolder.decided == .init(folder: nil))
        let corrected = Activity(id: "relative", kind: .tool, toolName: "read", rawInputJSON: later.rawInputJSON)
        precondition(ConversationWorkAnchor([corrected])?.decided == .init(folder: nil))

        let start = Activity(id: "start", kind: .tool, title: String(repeating: "a", count: 5000), toolName: "other")
        let empty = ConversationWorkAnchor([start, first])!
        let noPath = try await empty.resolve(using: search)
        precondition(noPath == nil)
        let changed = Activity(id: first.id, kind: .tool, toolName: "read", rawInputJSON: late.rawInputJSON)
        let changedSnapshot = ConversationWorkAnchor([start, changed, later])!
        let cancelled = Task { try await changedSnapshot.resolve(using: search) }
        cancelled.cancel()
        do {
            _ = try await cancelled.value
            preconditionFailure("Cancelled search committed its anchor")
        } catch is CancellationError {}
        precondition(changedSnapshot.decided == nil)
        let found = try await changedSnapshot.resolve(using: search)
        precondition(found?.folder == "/one/two/three")

        let prefix = (0...ConversationToolLabel.inlineCount).map { Activity(id: "empty\($0)", kind: .tool) }
        let deferred = ConversationWorkAnchor(prefix + [late])!
        precondition(deferred.decided == nil)
        let absolute = try await deferred.resolve(using: search)
        precondition(absolute?.folder == "/one/two/three")
        precondition(ConversationWorkAnchor(prefix + [later])?.decided == absolute)
    }
}
