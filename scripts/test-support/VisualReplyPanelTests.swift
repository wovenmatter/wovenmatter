import AppKit

@main @MainActor private enum VisualReplyPanelTests {
    static func main() {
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
        content.hitTest(point)?.mouseDown(with: click)
        precondition(closes == 1 && panel.parent == nil && content.subviews.isEmpty)
        let reopened = open()
        let escape = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
            timestamp: 0, windowNumber: reopened.windowNumber, context: nil,
            characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53)!
        reopened.sendEvent(escape)
        precondition(closes == 2 && reopened.parent == nil && content.subviews.isEmpty)
        let last = open()
        owner.close()
        precondition(closes == 3 && last.parent == nil && content.subviews.isEmpty)
        print("Visual reply window checks passed.")
    }
}
