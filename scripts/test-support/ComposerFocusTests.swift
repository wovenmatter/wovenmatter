import AppKit
import SwiftUI

// Keep the native panel, editor and responder chain real. The fixture has
// no server, dictation, attachment handling or custom theme.
extension EnvironmentValues {
    @Entry var chatPanelPresence: ChatPanelPresence? = nil
}
@MainActor final class DictationEditor {
    func bind(_ view: NSTextView, identity: String) {}
}
@MainActor final class DictationModel {
    static let shared = DictationModel()
    var activeEditor: DictationEditor?
}
enum ComposerPasteboardAttachments {
    static let types: [NSPasteboard.PasteboardType] = []
    static func holdsAttachments(_ board: NSPasteboard) -> Bool { false }
    static func attach(from board: NSPasteboard, _ action: ([URL]) -> Bool) -> Bool { false }
}
enum WovenColors {
    static func noteForeground() -> NSColor { .textColor }
}

@MainActor private final class Window: NSWindow {
    var acquisitions = 0

    override func makeFirstResponder(_ responder: NSResponder?) -> Bool {
        if responder is ComposerNativeTextView, responder !== firstResponder {
            acquisitions += 1
            precondition(acquisitions <= 6, "Focus loop in offscreen test")
        }
        return super.makeFirstResponder(responder)
    }
}

private struct Fixture: View {
    let name: String
    let presence: ChatPanelPresence
    let generation: Int?
    @State private var focus = ComposerFocus()

    var body: some View {
        if !name.isEmpty {
            // Model a stale true binding throughout the transition.
            ComposerTextEditor(text: .constant(""), isFocused: .constant(true), focus: focus,
                               placeholder: name, maximumVisibleLines: 3, onSubmit: {},
                               onTab: { false }, onCommandNavigation: { _ in false })
                .environment(\.chatPanelPresence, presence)
                .onChange(of: generation, initial: true) { _, value in focus.requestOnce(value) }
        }
    }
}

@main @MainActor private enum ComposerFocusTests {
    typealias Panel = ChatPanelContainer<Fixture, String, NSObject>

    // A layout pass can itself outlast a fixed delay on a busy build machine.
    // Wait for queued callbacks and the work they schedule on the following turn.
    @MainActor final class Marker { var reached = false }

    static func drain() {
        let deadline = Date().addingTimeInterval(10)
        for _ in 0..<3 {
            let marker = Marker()
            DispatchQueue.main.async { marker.reached = true }
            repeat {
                RunLoop.main.run(until: Date().addingTimeInterval(0.01))
                precondition(Date() < deadline, "Main queue did not drain")
            } while !marker.reached
        }
    }

    static func panelTest(recycle: Bool) {
        let frame = NSRect(x: 0, y: 0, width: 400, height: 150)
        let window = Window(contentRect: frame, styleMask: .titled, backing: .buffered, defer: false)
        let panel = Panel(frame: frame)
        window.contentView!.addSubview(panel)
        func show(_ key: String?, _ name: String) {
            panel.show(key, name, makeActions: NSObject.init, updateActions: { _ in }) { _, presence in
                Fixture(name: name, presence: presence, generation: 1)
            }
            panel.layoutSubtreeIfNeeded()
        }
        func prepare(_ name: String) {
            panel.prepare(name, name, makeActions: NSObject.init, updateActions: { _ in }) { _, presence in
                Fixture(name: name, presence: presence, generation: 42)
            }
            panel.layoutSubtreeIfNeeded()
        }
        func focused() -> String? {
            (window.firstResponder as? ComposerNativeTextView)?.placeholderString
        }

        show(nil, "Draft")
        drain()
        precondition(focused() == "Draft")
        if recycle {
            for i in 0..<16 { prepare("Cached \(i)") }
            drain()
            precondition(ChatPanelKeeping.isFull && focused() == "Draft")
        }
        // First send replaces the unkeyed draft, sometimes with a recycled host.
        show("session", "Started")
        drain()
        precondition(focused() == "Started" && window.acquisitions == 2,
                     "First send recycled=\(recycle), owner=\(focused() ?? "none"), acquisitions=\(window.acquisitions)")
        prepare("Other")
        drain()
        precondition(focused() == "Started")
        show("Other", "Other")
        show("session", "Started")
        drain()
        precondition(focused() != "Other", "Superseded handoff took focus")
        let field = NSTextView(frame: frame)
        window.contentView!.addSubview(field)
        precondition(window.makeFirstResponder(field))
        for i in 0..<10 {
            show("session", "Updated \(i)")
            drain()
            precondition(window.firstResponder === field, "A redraw stole focus")
        }
        let current = panel.subviews.first { !$0.isHidden && $0.alphaValue == 1 }!
        func findComposer(in view: NSView) -> ComposerNativeTextView? {
            if let editor = view as? ComposerNativeTextView { return editor }
            for child in view.subviews {
                if let editor = findComposer(in: child) { return editor }
            }
            return nil
        }
        let outgoing = findComposer(in: current)!
        precondition(window.makeFirstResponder(outgoing))
        prepare("Empty")
        show("Empty", "")
        drain()
        precondition(window.firstResponder !== outgoing && outgoing.isHiddenOrHasHiddenAncestor)
        window.contentView = nil
    }

    static func competingEditors() {
        let frame = NSRect(x: 0, y: 0, width: 450, height: 200)
        let window = Window(contentRect: frame, styleMask: .titled, backing: .buffered, defer: false)
        let first = ComposerFocus()
        let second = ComposerFocus()
        func editor(_ focus: ComposerFocus, _ name: String) -> ComposerTextEditor {
            ComposerTextEditor(text: .constant(""), isFocused: .constant(true), focus: focus,
                               placeholder: name, maximumVisibleLines: 3, onSubmit: {},
                               onTab: { false }, onCommandNavigation: { _ in false })
        }
        let a = NSHostingView(rootView: editor(first, "Draft"))
        let b = NSHostingView(rootView: editor(second, "Started"))
        for (host, focus) in [(a, first), (b, second)] {
            host.frame = frame
            window.contentView!.addSubview(host)
            host.layoutSubtreeIfNeeded()
            focus.requestOnce(1)
            drain()
        }
        let owner = window.firstResponder
        precondition(window.acquisitions == 2)
        for i in 0..<10 {
            a.rootView = editor(first, "Draft \(i)")
            b.rootView = editor(second, "Started \(i)")
            first.requestOnce(1)
            drain()
            precondition(window.firstResponder === owner && window.acquisitions == 2)
        }
        first.request(true)
        first.request(false)
        drain()
        precondition(window.firstResponder === owner)
        first.request(true)
        a.isHidden = true
        drain()
        a.isHidden = false
        drain()
        precondition(window.firstResponder === owner)
        first.requestOnce(2)
        drain()
        precondition(window.acquisitions == 3 && window.firstResponder !== owner)
    }

    static func typingImmediatelyAfterSend() {
        final class Draft { var text = "first message" }
        let draft = Draft()
        let editor = ComposerTextEditor(
            text: Binding(get: { draft.text }, set: { draft.text = $0 }),
            isFocused: .constant(true), focus: ComposerFocus(), placeholder: "Message",
            maximumVisibleLines: 3, onSubmit: { draft.text = "" },
            onTab: { false }, onCommandNavigation: { _ in false })
        let coordinator = editor.makeCoordinator()
        let view = ComposerNativeTextView()
        view.string = draft.text
        view.delegate = coordinator
        editor.onSubmit()
        // Before updateNSView has had a chance to clear the submitted text.
        coordinator.prepareInput(for: view)
        view.insertText("next", replacementRange: view.selectedRange())
        precondition(draft.text == "next" && view.string == "next")
    }

    static func main() {
        _ = NSApplication.shared
        typingImmediatelyAfterSend()
        competingEditors()
        panelTest(recycle: false)
        panelTest(recycle: true)

        let burst = ComposerFocus.Burst()
        for _ in 0..<20 { precondition(burst.admit(at: 0)) }
        var faults = 0
        for i in 1...500 {
            precondition(!burst.admit(at: Double(i) / 100) { faults += 1 })
        }
        precondition(faults == 1 && burst.admit(at: 6.1))
        print("Composer focus checks passed.")
    }
}
