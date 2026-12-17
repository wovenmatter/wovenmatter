import AppKit
import SwiftUI

@main @MainActor private enum VisualReplyPanelTests {
    static func main() async {
        _ = NSApplication.shared
        let frame = NSRect(x: -8000, y: -8000, width: 1320, height: 860)
        let owner = NSWindow(contentRect: frame, styleMask: .titled, backing: .buffered, defer: false)
        owner.isReleasedWhenClosed = false
        let content = owner.contentView!
        var closes = 0

        func open() -> VisualReplyWindow {
            let panel = VisualReplyWindow()
            panel.onClose = { closes += 1 }
            panel.show(over: owner)
            precondition(panel.parent === owner && panel.styleMask.contains(.resizable))
            precondition(panel.frame.width > 1000 && panel.frame.height > 680)
            precondition(panel.frame.height < owner.frame.height)
            return panel
        }

        let panel = open()
        panel.setContentSize(NSSize(width: 860, height: 540))
        precondition(panel.contentView?.frame.size == NSSize(width: 860, height: 540))
        let point = NSPoint(x: 20, y: 20)
        let click = NSEvent.mouseEvent(with: .leftMouseDown, location: point, modifierFlags: [],
            timestamp: 0, windowNumber: owner.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1)!
        owner.sendEvent(click)
        precondition(closes == 1 && panel.parent == nil && content.subviews.isEmpty)

        let secondary = open()
        let rightClick = NSEvent.mouseEvent(with: .rightMouseDown, location: point, modifierFlags: [],
            timestamp: 0, windowNumber: owner.windowNumber, context: nil, eventNumber: 2, clickCount: 1, pressure: 1)!
        owner.sendEvent(rightClick)
        precondition(closes == 2 && secondary.parent == nil && content.subviews.isEmpty)

        let reopened = open()
        let escape = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
            timestamp: 0, windowNumber: reopened.windowNumber, context: nil,
            characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53)!
        let editor = NSTextView()
        reopened.contentView = editor
        precondition(reopened.makeFirstResponder(editor))
        editor.setMarkedText("仮", selectedRange: NSRange(location: 1, length: 0),
                             replacementRange: NSRange(location: NSNotFound, length: 0))
        precondition(editor.hasMarkedText())
        reopened.sendEvent(escape)
        precondition(reopened.parent === owner)
        editor.unmarkText()
        reopened.sendEvent(escape)
        precondition(closes == 3 && reopened.parent == nil && content.subviews.isEmpty)

        // Removing the whole chat host need not hide or dismantle its SwiftUI row.
        let host = NSView(frame: content.bounds)
        let anchor = VisualReplyPanel<Color, Text>.Anchor(page: .blue, controls: Text("Zoom"))
        anchor.panel.onClose = { closes += 1 }
        host.addSubview(anchor)
        content.addSubview(host)
        precondition(anchor.panel.parent === owner)
        host.removeFromSuperview()
        content.addSubview(host)
        await nextTurn()
        precondition(anchor.panel.parent === owner)
        host.removeFromSuperview()
        await nextTurn()
        precondition(closes == 4 && anchor.panel.parent == nil && content.subviews.isEmpty)

        let last = open()
        owner.close()
        precondition(closes == 5 && last.parent == nil && content.subviews.isEmpty)
        print("Visual reply window checks passed.")
    }

    private static func nextTurn() async {
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
    }
}
