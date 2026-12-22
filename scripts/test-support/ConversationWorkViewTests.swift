import SwiftUI

// Neighbours of the real work view that this tool-only turn does not use.
enum SettingsMetrics { static let pageWidth: CGFloat = 720 }
enum PanelControlButton { static let size: CGFloat = 24 }
enum ConversationComposer { static let verticalPadding: CGFloat = 10 }
@Observable final class SettingsStore {
    func logoStyle<Style: AgentLogoStyle>(_ style: Style.Type) -> Style { Style.defaultStyle }
}
struct ConversationResponse: View {
    enum Style {
        case commentary, reasoning, plainReasoning
        static let plainLinePitch: CGFloat = 19
        var inkOpacity: Double { 0.7 }
    }
    let content: String
    let isStreaming: Bool
    let showsCopyButton: Bool
    var style: Style = .commentary
    var trailingAccessory: AnyView? = nil
    var body: some View { EmptyView() }
}
struct ConversationRunningDots: View { var body: some View { EmptyView() } }
struct ConversationHTMLRenderView: View {
    let reference: ConversationHTMLRenderReference
    var body: some View { EmptyView() }
}
struct ConversationSubagentRow: View {
    let child: AgentRunSubagent
    var body: some View { EmptyView() }
}

@MainActor @Observable private final class WorkWindow {
    let state = ConversationTranscriptState()
    var jump = 0
    @ObservationIgnored var visible = CGRect.zero
    @ObservationIgnored var height: CGFloat = 0

    func show(_ item: String, _ open: Bool) {
        state.setExpanded(ConversationTranscriptState.disclosureKey(runID: "run", itemID: item), open)
    }
}

private struct WorkScroll: View {
    let model: WorkWindow
    let records: [WorkspaceRunActivityRecord]

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(spacing: 0) {
                    Color.clear.frame(height: 1).id("start")
                    ConversationWorkTranscript(run: .init(id: "run", conversationID: "chat", status: .running),
                                               presentation: nil, records: records)
                    Color.clear.frame(height: 1).id("end")
                }
                .fixedSize(horizontal: false, vertical: true)
            }
            .onScrollGeometryChange(for: CGRect.self) { $0.visibleRect } action: { _, rect in model.visible = rect }
            .onScrollGeometryChange(for: CGFloat.self) { $0.contentSize.height } action: { _, height in model.height = height }
            .onChange(of: model.jump) { _, jump in
                if jump == 0 { proxy.scrollTo("start", anchor: .top) }
                else { proxy.scrollTo("end", anchor: .bottom) }
            }
        }
        .environment(\.conversationFolder, "/project")
        .environment(\.conversationTranscriptState, model.state)
    }
}

// A tall open result near the end must not change the estimated height of
// the other calls, or disappear as its block moves offscreen and back.
@MainActor func checkLiveWorkScroll() {
    _ = NSApplication.shared
    let model = WorkWindow()
    model.show("turn:running", true)
    let output = String(repeating: "line\n", count: 20)
    // Mix symbols with different heights, command text and ordinary labels.
    let calls = [("other", "Check"), ("execute", "cat file"), ("execute", "echo 日本語"), ("other", "👀")]
    let rows = (0..<192).map { i in
        let (name, title) = calls[i % calls.count]
        let tool = AgentRunActivity(id: "call\(i)", kind: .tool, title: title, status: "completed",
                                    toolName: name, rawInputJSON: "{}", rawOutputJSON: output)
        return WorkspaceRunActivityRecord(id: tool.id, runID: "run", conversationID: "chat", activity: tool,
                                          createdAt: "", sequence: Int64(i))
    }
    let frame = NSRect(x: 0, y: 0, width: 820, height: 600)
    let window = NSWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
    let host = NSHostingView(rootView: WorkScroll(model: model, records: rows))
    window.contentView = host
    host.frame = frame
    window.alphaValue = 0
    window.orderBack(nil)
    defer { window.orderOut(nil) }

    func waitUntil(_ ready: () -> Bool) {
        let deadline = Date().addingTimeInterval(10)
        var stable = 0
        while stable < 5 && Date() < deadline {
            let before = model.height
            host.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
            stable = ready() && before == model.height ? stable + 1 : 0
        }
        precondition(stable == 5, "Work scroll stalled at \(model.visible) of \(model.height)")
    }
    waitUntil { model.height > 3_000 }
    let closed = model.height
    model.jump = 1
    waitUntil { abs(model.visible.maxY - closed) < 1 }
    model.show("activity:call190", true)
    waitUntil { model.height > closed + 100 }
    let open = model.height
    model.jump = 0
    waitUntil { abs(model.visible.minY) < 1 }
    precondition(abs(model.height - open) < 1)
    model.jump = 2
    waitUntil { abs(model.visible.maxY - open) < 1 }
    precondition(abs(model.height - open) < 1)
    model.show("activity:call190", false)
    waitUntil { abs(model.height - closed) < 1 }
}
