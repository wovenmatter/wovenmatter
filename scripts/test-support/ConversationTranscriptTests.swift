import Foundation
import WovenProtocol

// The transcript projection and row band need no runtime, files or work views.
enum AgentRuntimeKind {}
enum AgentMessageAttachmentKind: Hashable {}
enum WorkspaceSessionDeliveryKind: Hashable {}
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

@main @MainActor private enum ConversationTranscriptTests {
    static func main() {
        reports()
        fold()
    }

    static func reports() {
        func message(_ kind: Notice.Kind, _ marks: [SubagentMark]) -> WorkspaceMessageRecord {
            WorkspaceMessageRecord(id: "notice", conversationID: "chat", role: .system, content: "",
                                   status: .complete, createdAt: Date(),
                                   notice: Notice(kind: kind, text: "", subagents: marks))
        }
        let card = message(.subagentStarted, [SubagentMark(sessionID: "child")])
        let reports = [3, 7, 12].map {
            message(.subagentReport, [SubagentMark(sessionID: "child", outcome: .finished, through: $0)])
        }
        let shown = ([card] + reports).compactMap { $0.forTranscript(independentSessionIDs: []) }
        precondition(shown == [card])

        let result = SubagentMark(sessionID: "child", outcome: .failed, through: 15)
        let question = SubagentMark(sessionID: "other", outcome: .question, promptID: "prompt")
        let independent = SubagentMark(sessionID: "separate", outcome: .finished, through: 2)
        let mixed = message(.subagentReport, [result, question, independent])
        let visible = mixed.forTranscript(independentSessionIDs: ["separate"])
        precondition(visible?.notice?.subagents == [question, independent])
        precondition(mixed.notice?.subagents == [result, question, independent])
        let stop = message(.subagentsStopped, [SubagentMark(sessionID: "child", outcome: .unreachable)])
        precondition(stop.forTranscript(independentSessionIDs: []) == stop)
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
