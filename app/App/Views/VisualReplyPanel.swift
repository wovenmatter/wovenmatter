import AppKit
import SwiftUI

/// Mounted only while expanded. The row supplies the page and zoom controls,
/// and identifies the right window even when two windows show the same chat.
struct VisualReplyPanel<Page: View, Controls: View>: NSViewRepresentable {
    let title: String
    let page: Page
    let controls: Controls
    let onClose: () -> Void

    func makeNSView(context: Context) -> Anchor {
        Anchor(page: page, controls: controls)
    }

    func updateNSView(_ anchor: Anchor, context: Context) {
        anchor.panel.title = title
        anchor.panel.appearance = anchor.window?.effectiveAppearance
        anchor.panel.onClose = onClose
        anchor.page.rootView = page
        anchor.controls.rootView = controls
    }

    static func dismantleNSView(_ anchor: Anchor, coordinator: ()) {
        anchor.panel.onClose = nil
        anchor.panel.close()
    }

    final class Anchor: NSView {
        let panel = VisualReplyWindow()
        let page: NSHostingView<Page>
        let controls: NSHostingView<Controls>

        init(page: Page, controls: Controls) {
            self.page = NSHostingView(rootView: page)
            self.controls = NSHostingView(rootView: controls)
            super.init(frame: .zero)
            self.page.sizingOptions = []
            panel.contentView = self.page
            let accessory = NSTitlebarAccessoryViewController()
            accessory.layoutAttribute = .right
            self.controls.setFrameSize(self.controls.fittingSize)
            accessory.view = self.controls
            panel.addTitlebarAccessoryViewController(accessory)
        }

        required init?(coder: NSCoder) { fatalError() }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let window, !isHiddenOrHasHiddenAncestor {
                panel.show(over: window)
            } else if panel.parent != nil {
                // A layout change can detach a whole chat host without hiding
                // or dismantling the row. Allow a move within the same window.
                DispatchQueue.main.async { [weak self, panel] in
                    if self?.window !== panel.parent { panel.close() }
                }
            }
        }

        // A chat can stay mounted, hidden, when the person switches chats.
        override func viewDidHide() {
            super.viewDidHide()
            panel.close()
        }

        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }
}

/// A child window keeps native dragging, edge resizing and zoom. Only its
/// own workspace is dimmed, and the dismissal click never reaches the chat.
final class VisualReplyWindow: NSPanel {
    private let backdrop = Backdrop()
    var onClose: (() -> Void)?

    init() {
        super.init(contentRect: .zero, styleMask: [.titled, .closable, .resizable],
                   backing: .buffered, defer: true)
        isReleasedWhenClosed = false
        isRestorable = false
        hidesOnDeactivate = false
        setAccessibilityModal(true)
        collectionBehavior = [.fullScreenAuxiliary]
        minSize = NSSize(width: 400, height: 280)
        backdrop.wantsLayer = true
        backdrop.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.8).cgColor
        backdrop.autoresizingMask = [.width, .height]
        backdrop.dismiss = { [weak self] in self?.close() }
    }

    func show(over owner: NSWindow) {
        guard let content = owner.contentView, parent == nil else { return }
        let visible = owner.screen?.visibleFrame ?? owner.frame
        // Leave enough of the workspace exposed to dismiss, even in a small
        // window. A narrow chat can still open a wider page.
        let size = NSSize(
            width: min(visible.width * 0.9, max(1024, owner.frame.width * 0.9)).rounded(),
            height: (min(visible.height, owner.frame.height) * 0.9).rounded())
        let origin = NSPoint(
            x: min(max(visible.minX, owner.frame.midX - size.width / 2), visible.maxX - size.width),
            y: min(max(visible.minY, owner.frame.midY - size.height / 2), visible.maxY - size.height))
        setFrame(NSRect(origin: origin, size: size), display: false)
        appearance = owner.effectiveAppearance
        backdrop.frame = content.bounds
        content.addSubview(backdrop)
        NotificationCenter.default.addObserver(self, selector: #selector(ownerClosing),
                                               name: NSWindow.willCloseNotification, object: owner)
        owner.addChildWindow(self, ordered: .above)
        makeKeyAndOrderFront(nil)
    }

    private var composingText: Bool {
        (firstResponder as? NSTextInputClient)?.hasMarkedText() == true
    }

    override func sendEvent(_ event: NSEvent) {
        // Let the text input method handle Escape during composition.
        if event.type == .keyDown, event.keyCode == 53, !composingText {
            close()
            return
        }
        super.sendEvent(event)
    }

    override func cancelOperation(_ sender: Any?) {
        // A text responder can pass Escape back up to NSPanel, which closes by default.
        guard !composingText else { return }
        super.cancelOperation(sender)
    }

    @objc private func ownerClosing(_ notification: Notification) { close() }

    override func close() {
        guard let parent else { return }
        NotificationCenter.default.removeObserver(self, name: NSWindow.willCloseNotification, object: parent)
        parent.removeChildWindow(self)
        backdrop.removeFromSuperview()
        super.close()
        onClose?()
        onClose = nil
    }

    private final class Backdrop: NSView {
        var dismiss: (() -> Void)?
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
        override func menu(for event: NSEvent) -> NSMenu? { nil }
        override func mouseDown(with event: NSEvent) { dismiss?() }
        override func rightMouseDown(with event: NSEvent) { dismiss?() }
        override func otherMouseDown(with event: NSEvent) { dismiss?() }
        override func scrollWheel(with event: NSEvent) {}
    }
}
