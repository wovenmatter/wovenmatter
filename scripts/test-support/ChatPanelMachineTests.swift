/// A link opens on the machine that what the panel shows runs on, beside that panel.
@main
struct ChatPanelMachineTests {
    static func main() {
        // "moved" ran on "old" when the panel opened it, and runs on "new" now.
        func machine(_ panel: ChatPanel) -> String? {
            panel.machineID(ofChannel: { ["moved": "new"][$0] }, ofChat: { ["chat": "other"][$0] })
        }
        let main = ChannelTarget(machineID: "old", channelID: "moved")
        let thread = ChannelTarget(machineID: "old", channelID: "moved", conversationID: 7)
        precondition(machine(ChatPanel(id: .primary, conversationID: nil, channelTarget: main)) == "new")
        precondition(machine(ChatPanel(id: .primary, conversationID: nil, channelTarget: thread)) == "new")
        precondition(machine(ChatPanel(id: .primary, conversationID: "chat")) == "other")
        precondition(machine(ChatPanel(id: .primary, conversationID: nil)) == nil)

        // The browser opens beside the panel its link came from, which keeps its view: a chat made again loses the reader's place.
        var state = ChatPanelState(primaryConversationID: "first")
        let second = ChatPanelID(rawValue: "second")
        precondition(state.addPanel(from: .primary, newPanelID: second, conversationID: "chat"))
        var fromFirst = state
        fromFirst.presentAsset(beside: .primary)
        precondition(fromFirst.panels.map(\.conversationID) == ["first"] && fromFirst.primary.viewID == .primary)
        // A note, or a tab from the sidebar, opens beside the active panel: the one just added.
        var fromSidebar = state
        fromSidebar.presentAsset()
        precondition(fromSidebar.panels.map(\.conversationID) == ["chat"] && fromSidebar.primary.viewID == second)
        state.presentAsset(beside: second)
        precondition(state.panels.map(\.conversationID) == ["chat"])
        precondition(state.primary.id == .primary && state.primary.viewID == second && state.activePanelID == .primary)
        // The workspace then hears that the pane shows: nothing moves again.
        state.presentAsset()
        precondition(state.primary.conversationID == "chat" && state.primary.viewID == second)
        print("Chat panel machine checks passed")
    }
}
