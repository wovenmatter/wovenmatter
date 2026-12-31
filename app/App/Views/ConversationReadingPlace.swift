import AppKit
import SwiftUI

/// Keeps the line the reader is on where it is when the panel's width
/// changes, as when a browser tab opens beside the chat: the text above it
/// wraps again, and the same offset would show another part of the chat.
/// Nothing is measured while scrolling, only as the width changes
/// (`ChatPanelHostingView`). A transcript following its end keeps the end.
struct ConversationReadingPlace: NSViewRepresentable {
    let follows: () -> Bool
    /// Scrolls the transcript to an offset, as `scrollTo(y:)` takes it.
    let scroll: (CGFloat) -> Void

    func makeNSView(context: Context) -> ConversationReadingPlaceView { ConversationReadingPlaceView() }

    func updateNSView(_ view: ConversationReadingPlaceView, context: Context) {
        view.follows = follows
        view.scroll = scroll
    }

    static func dismantleNSView(_ view: ConversationReadingPlaceView, coordinator: ()) {
        // They hold the transcript's state.
        view.follows = { true }
        view.scroll = { _ in }
    }
}

final class ConversationReadingPlaceView: NSView, ChatPanelWidthObserver {
    fileprivate var follows: () -> Bool = { true }
    fileprivate var scroll: (CGFloat) -> Void = { _ in }

    private enum Place {
        /// A character of a reply, and how far below its line's top.
        case line(Weak, character: Int, below: CGFloat)
        /// Between two replies, and how far from the first to the second.
        case between(Weak?, Weak?, fraction: CGFloat)
    }
    private struct Weak { weak var reply: ConversationResponseViewport? }

    /// The place held, and where it is below the top of what shows. Kept
    /// after a change: the next one holds the same place while the reader
    /// stays there, so going back to a width goes back to the same offset.
    private var held: (place: Place, y: CGFloat, click: TimeInterval?)?

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard window != nil else { return }
        var view = superview
        while let next = view, !(next is any ChatPanelWidthHost) { view = next.superview }
        (view as? any ChatPanelWidthHost)?.widthObservers.add(self)
    }

    func panelWidthWillChange() {
        guard let scrollView = enclosingScrollView, let document = scrollView.documentView else { return }
        guard !follows() else { return held = nil }
        let visible = scrollView.contentView.bounds
        let click = clicked(in: scrollView.contentView)
        // One click can change the width in many steps, as an animation does.
        if let held, let now = position(of: held.place, in: document), abs(now - visible.minY - held.y) < 1,
           click == nil || click?.time == held.click { return }
        // What was clicked stays at its height; otherwise the first line below the floating buttons.
        let point = click?.point ?? NSPoint(x: visible.minX, y: visible.minY + ConversationMetrics.topInset)
        held = (place(at: scrollView.contentView.convert(point, to: document), in: document), point.y - visible.minY, click?.time)
    }

    /// Puts the place back once the panel is laid out at its new width.
    func panelLaidOut() -> Bool {
        guard let held, let scrollView = enclosingScrollView, let document = scrollView.documentView,
              let now = position(of: held.place, in: document) else { return false }
        let visible = scrollView.contentView.bounds
        let offset = max(0, min(now - held.y, document.frame.height - visible.height))
        guard abs(offset - visible.minY) >= 0.5 else { return false }
        scroll(offset + scrollView.contentInsets.top)
        return true
    }

    /// Where in the transcript the reader just clicked, if that is what changes the width.
    private func clicked(in clip: NSView) -> (point: NSPoint, time: TimeInterval)? {
        guard let event = NSApp.currentEvent, event.type == .leftMouseDown || event.type == .leftMouseUp,
              event.window === window else { return nil }
        let point = clip.convert(event.locationInWindow, from: nil)
        return clip.bounds.contains(point) ? (point, event.timestamp) : nil
    }

    private func place(at point: NSPoint, in document: NSView) -> Place {
        let y = point.y
        var above: (reply: ConversationResponseViewport, y: CGFloat)?
        var below: (reply: ConversationResponseViewport, y: CGFloat)?
        for reply in Self.replies(in: document) {
            let frame = reply.convert(reply.bounds, to: document)
            if frame.maxY <= y {
                if above.map({ $0.y < frame.maxY }) ?? true { above = (reply, frame.maxY) }
            } else if frame.minY > y {
                if below.map({ $0.y > frame.minY }) ?? true { below = (reply, frame.minY) }
            } else if let layout = reply.textView.layoutManager, let container = reply.textView.textContainer,
                      layout.numberOfGlyphs > 0 {
                let glyph = layout.glyphIndex(for: NSPoint(x: point.x - frame.minX, y: y - frame.minY), in: container)
                let top = layout.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil).minY
                return .line(Weak(reply: reply), character: layout.characterIndexForGlyph(at: glyph), below: y - frame.minY - top)
            }
        }
        let start = above?.y ?? 0, end = below?.y ?? document.bounds.height
        return .between(above.map { Weak(reply: $0.reply) }, below.map { Weak(reply: $0.reply) },
                        fraction: end > start ? (y - start) / (end - start) : 0)
    }

    /// Where a place is in the transcript now; nil when its reply is no longer drawn.
    private func position(of place: Place, in document: NSView) -> CGFloat? {
        func frame(_ held: Weak) -> CGRect? {
            guard let reply = held.reply, reply.isDescendant(of: document) else { return nil }
            return reply.convert(reply.bounds, to: document)
        }
        switch place {
        case .line(let held, let character, let below):
            guard let frame = frame(held), let text = held.reply?.textView, let layout = text.layoutManager,
                  character < (text.string as NSString).length else { return nil }
            let line = layout.lineFragmentRect(forGlyphAt: layout.glyphIndexForCharacter(at: character), effectiveRange: nil)
            return frame.minY + line.minY + below
        case .between(let above, let below, let fraction):
            let start = above.map(frame), end = below.map(frame)
            // Held by a reply that is gone.
            if case .some(.none) = start { return nil }
            if case .some(.none) = end { return nil }
            let from = start??.maxY ?? 0, to = end??.minY ?? document.bounds.height
            return from + (to - from) * fraction
        }
    }

    /// The transcript's replies, without those in a scroll view of their own.
    private static func replies(in view: NSView) -> [ConversationResponseViewport] {
        if let reply = view as? ConversationResponseViewport { return [reply] }
        return view.subviews.flatMap { $0 is NSScrollView ? [] : replies(in: $0) }
    }
}
