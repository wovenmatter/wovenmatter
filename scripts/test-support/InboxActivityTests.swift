import Foundation
import WovenProtocol

/// Where the Inbox places a thread: under Working while it or a subagent of it runs.
@main
struct InboxActivityTests {
    static func main() {
        func subagent(_ activity: SessionActivity, awaiting: Prompt.Kind? = nil) -> WorkspaceConversationRecord {
            WorkspaceConversationRecord(id: UUID().uuidString, machineID: "m", runtime: .codex, runtimeName: "Codex",
                                        title: "", listedUnread: false, pinOrder: 0, isArchived: false,
                                        activity: activity, awaiting: awaiting)
        }
        func inbox(_ own: SessionActivity, _ subagents: [WorkspaceConversationRecord] = []) -> SessionActivity {
            .inInbox(own: own, subagents: subagents)
        }
        // Its own turn decides while one runs.
        precondition(inbox(.working) == .working && inbox(.blocked) == .blocked)
        precondition(inbox(.working, [subagent(.blocked, awaiting: .approval)]) == .working)
        precondition(inbox(.blocked, [subagent(.working)]) == .blocked)
        // Between its turns, a subagent's keeps it under Working.
        precondition(inbox(.idle, [subagent(.idle), subagent(.working)]) == .working)
        precondition(inbox(.failed("x"), [subagent(.working)]) == .working)
        // An approval may need the person; its parent answers a question.
        precondition(inbox(.idle, [subagent(.working), subagent(.blocked, awaiting: .approval)]) == .blocked)
        precondition(inbox(.idle, [subagent(.blocked, awaiting: .question)]) == .working)
        // Nothing runs.
        precondition(inbox(.idle) == .idle && inbox(.failed("x")) == .idle)
        precondition(inbox(.idle, [subagent(.idle), subagent(.failed("x"))]) == .idle)
        print("Inbox activity tests passed.")
    }
}
