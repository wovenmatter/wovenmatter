import SwiftUI
import WovenProtocol

// The transcript projection and row band need no runtime, files or work views.
enum AgentRuntimeKind {}
enum AgentMessageAttachmentKind: Hashable {}
enum WorkspaceSessionDeliveryKind: Hashable {}
enum ConversationMetrics { static let turnGap: CGFloat = 24 }
extension ConversationGeometry { var isAtLiveEdge: Bool { endDistance <= 4 } }
struct WorkspaceRunActivityRecord {
    struct Activity { var htmlRender: String? }
    let activity: Activity
}
@MainActor struct ConversationTranscriptInteraction {
    static let none = Self(owner: NSObject()) {}
    let owner: AnyObject
    let perform: @MainActor () -> Void
    func callAsFunction() { perform() }
}

@MainActor @Observable final class ChatPanelPresence {
    var isShown = true
}
extension EnvironmentValues {
    @Entry var chatPanelPresence: ChatPanelPresence? = nil
}

@MainActor @Observable final class SessionStore {
    var runsByAssistantMessageID: [String: WorkspaceRunRecord] = [:]
    var independentSessionIDs: Set<String> = []
    var messages: [WorkspaceMessageRecord] = []
    var isOwnerReachable = false
    var hasOlderMessages: Bool { !older.isEmpty }
    var loads = 0
    var older: [WorkspaceMessageRecord] = []

    func loadOlderMessages() async -> Bool {
        loads += 1
        await Task.yield()
        guard isOwnerReachable, !older.isEmpty else { return false }
        messages.insert(older.removeFirst(), at: 0)
        return true
    }
}

struct ConversationTextButton: View {
    static var retry: (() -> Void)?
    init(_ title: String, action: @escaping () -> Void) { Self.retry = action }
    var body: some View { Color.clear }
}

private struct History: View {
    let session: SessionStore
    var body: some View {
        if session.hasOlderMessages {
            ConversationHistoryLoader(nearTop: ConversationMessageRow.rows(of: session).isEmpty) {
                await ConversationHistoryLoader.readPage(of: session)
            }
            .id(session.isOwnerReachable)
        }
    }
}

@main @MainActor private enum ConversationTranscriptTests {
    static func main() {
        _ = NSApplication.shared
        reports()
        fold()
        print("Conversation transcript checks passed")
    }

    static func reports() {
        func message(_ kind: Notice.Kind, _ marks: [SubagentMark], id: String = "notice") -> WorkspaceMessageRecord {
            WorkspaceMessageRecord(id: id, conversationID: "chat", role: .system, content: "",
                                   status: .complete, createdAt: Date(),
                                   notice: Notice(kind: kind, text: "", subagents: marks))
        }
        let card = message(.subagentStarted, [SubagentMark(sessionID: "child")])
        let reports = [3, 7, 12].map { (end: Int) in
            message(.subagentReport, [SubagentMark(sessionID: "child", outcome: .finished, through: end)], id: "report-\(end)")
        }
        let session = SessionStore()
        session.messages = [card] + reports
        precondition(ConversationMessageRow.rows(of: session).map(\.message) == [card])
        history(card: card, reports: reports)

        let result = SubagentMark(sessionID: "child", outcome: .failed, through: 15)
        let question = SubagentMark(sessionID: "other", outcome: .question, promptID: "prompt")
        let independent = SubagentMark(sessionID: "separate", outcome: .finished, through: 2)
        let mixed = message(.subagentReport, [result, question, independent])
        session.messages = [mixed]
        precondition(ConversationMessageRow.rows(of: session).first?.message.notice?.subagents == [question])
        session.independentSessionIDs = ["separate"]
        precondition(ConversationMessageRow.rows(of: session).first?.message.notice?.subagents == [question, independent])
        precondition(session.messages.first?.notice?.subagents == [result, question, independent])
        let stop = message(.subagentsStopped, [SubagentMark(sessionID: "child", outcome: .unreachable)])
        precondition(stop.forTranscript(independentSessionIDs: []) == stop)
    }

    // The first page contains only hidden completions. The local history
    // is missing. Retry manually, then reconnect and page past another report.
    static func history(card: WorkspaceMessageRecord, reports: [WorkspaceMessageRecord]) {
        let session = SessionStore()
        session.messages = Array(reports.dropFirst())
        session.older = [reports[0], card]
        let frame = NSRect(x: 0, y: 0, width: 400, height: 120)
        let window = NSWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
        let host = NSHostingView(rootView: History(session: session))
        window.contentView = host
        host.frame = frame
        window.alphaValue = 0
        window.orderBack(nil)
        defer { window.orderOut(nil) }
        func waitUntil(_ ready: () -> Bool) {
            let deadline = Date().addingTimeInterval(3)
            while !ready() && Date() < deadline {
                host.layoutSubtreeIfNeeded()
                RunLoop.main.run(until: Date().addingTimeInterval(0.01))
            }
            precondition(ready(), "History stalled after \(session.loads) page requests")
        }
        waitUntil { ConversationTextButton.retry != nil }
        precondition(session.loads == 1)
        let retry = ConversationTextButton.retry
        ConversationTextButton.retry = nil
        retry?()
        waitUntil { ConversationTextButton.retry != nil }
        precondition(session.loads == 2)
        ConversationTextButton.retry = nil
        session.isOwnerReachable = true
        waitUntil { !ConversationMessageRow.rows(of: session).isEmpty }
        precondition(session.loads == 4)
        precondition(ConversationMessageRow.rows(of: session).map(\.message) == [card])
    }

    // No new message or scroll after the fold. Ordinary rows below the turn
    // must replace their stand-in as soon as the shorter height is measured.
    static func fold() {
        struct Row: Identifiable { let id: String }
        let band = ConversationRowBand()
        let rows = ["work", "next", "reply"].map { Row(id: $0) }
        func drawn() -> [String] {
            band.pieces(rows, of: "chat", gap: { _ in 24 }, drawsAnyway: { $0.id == "work" })
                .compactMap { if case .row(let row) = $0 { row.id } else { nil } }
        }
        let all = rows.map(\.id)
        precondition(drawn() == all)
        band.measured("work", height: 5000)
        band.measured("next", height: 40)
        band.measured("reply", height: 80)
        band.shows(0...800)
        if band.drawsEveryRow {
            precondition(drawn() == all)
            return
        }
        precondition(drawn() == ["work"])
        let before = band.passes
        band.measured("work", height: 120)
        let deadline = Date().addingTimeInterval(3)
        while band.passes == before && Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
        precondition(band.passes == before + 1, "Folding work must request a layout pass")
        precondition(drawn() == all)
    }
}
