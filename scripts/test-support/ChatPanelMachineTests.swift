/// A link opens on the machine that what the panel shows runs on.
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
        print("Chat panel machine checks passed")
    }
}
