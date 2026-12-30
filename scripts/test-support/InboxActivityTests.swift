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
        // A channel chat has the sessions it started itself, whichever machine the channel was on, and not those in Trash.
        func session(_ id: String, by manager: String?, archived: Bool = false) -> WorkspaceConversationRecord {
            WorkspaceConversationRecord(id: id, machineID: "m", runtime: .codex, runtimeName: "Codex", title: id,
                                        listedUnread: false, pinOrder: 0, isArchived: archived, activity: .idle, managerID: manager)
        }
        let started = ChannelChatKey.sessions([
            session("main", by: "channel:studio:b1:1"), session("thread", by: "channel:studio:b1:7"),
            session("before the move", by: "channel:laptop.2:b1:7"), session("other", by: "channel:studio:b2:7"),
            session("trashed", by: "channel:studio:b1:1", archived: true), session("chat's", by: "s-1"), session("own", by: nil),
        ]).mapValues { $0.map(\.id) }
        precondition(started == [ChannelChatKey(channelID: "b1", conversationID: 1): ["main"],
                                 ChannelChatKey(channelID: "b1", conversationID: 7): ["thread", "before the move"],
                                 ChannelChatKey(channelID: "b2", conversationID: 7): ["other"]])
        // Its card says where a session stands once a turn runs or has ended: only then can a report leave it to the card.
        var ended = session("ended", by: "channel:studio:b1:1", archived: true), working = session("working", by: "channel:studio:b1:7")
        ended.subagent = SubagentStanding(outcome: .failed)
        working.activity = .working
        var chats = session("chat's", by: "s-1")
        chats.subagent = SubagentStanding(outcome: .finished)
        precondition(ChannelChatKey.standing([ended, working, chats, session("new", by: "channel:studio:b1:1")]) == ["ended": "m", "working": "m"])
        precondition(SubagentStatus(ended, reachable: false) == nil)
        print("Inbox activity tests passed.")
    }
}
