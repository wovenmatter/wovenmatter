import AppKit
import SwiftUI

// Keep the panel, the scroll view and the text layout real. A reply is its
// text alone, and a message between two replies has no text view.
enum ConversationMetrics { static let topInset: CGFloat = 52 }
final class ComposerNativeTextView: NSTextView {}
enum ComposerFocus { @MainActor static func takeKeyboard(_ text: NSTextView, in window: NSWindow) {} }
final class ConversationResponseViewport: NSView {
    let textView = NSTextView(frame: .zero)
    override var isFlipped: Bool { true }

    init(_ text: String) {
        super.init(frame: .zero)
        textView.string = text
        textView.textContainerInset = .zero
        textView.textContainer?.lineFragmentPadding = 0
        addSubview(textView)
    }

    required init?(coder: NSCoder) { fatalError() }

    /// Measured on a copy, as a reply is: asking never changes what shows.
    func height(width: CGFloat) -> CGFloat {
        let storage = NSTextStorage(attributedString: textView.attributedString())
        let layout = NSLayoutManager()
        let container = NSTextContainer(size: NSSize(width: width, height: .greatestFiniteMagnitude))
        container.lineFragmentPadding = 0
        storage.addLayoutManager(layout)
        layout.addTextContainer(container)
        layout.ensureLayout(for: container)
        return ceil(layout.usedRect(for: container).height)
    }

    override func setFrameSize(_ size: NSSize) {
        super.setFrameSize(size)
        textView.frame = bounds
    }
}

private struct Reply: NSViewRepresentable {
    let text: String
    func makeNSView(context: Context) -> ConversationResponseViewport { ConversationResponseViewport(text) }
    func updateNSView(_ view: ConversationResponseViewport, context: Context) {}
    func sizeThatFits(_ proposal: ProposedViewSize, nsView: ConversationResponseViewport, context: Context) -> CGSize? {
        let width = proposal.width ?? 700
        return CGSize(width: width, height: nsView.height(width: width))
    }
}

@MainActor @Observable private final class Reader {
    var position = ScrollPosition()
    var follows = false
}

private struct Transcript: View {
    let reader: Reader

    var body: some View {
        @Bindable var reader = reader
        ScrollView {
            VStack(spacing: 24) {
                ForEach(0..<12, id: \.self) { row in
                    Text(words(60, from: row)).frame(maxWidth: .infinity, alignment: .leading)
                    Reply(text: words(400, from: row * 7))
                }
                Color.clear.frame(height: 40)
                    .background(ConversationReadingPlace(follows: { reader.follows }) { reader.position.scrollTo(y: $0) })
            }
        }
        .defaultScrollAnchor(.bottom, for: .initialOffset)
        .defaultScrollAnchor(reader.follows ? .bottom : .top, for: .sizeChanges)
        .scrollPosition($reader.position)
    }

    private func words(_ count: Int, from seed: Int) -> String {
        (0..<count).map { String(repeating: "w", count: 2 + ($0 * 31 + seed) % 9) }.joined(separator: " ")
    }
}

@main @MainActor private enum ConversationReadingPlaceTests {
    static func drain() {
        for _ in 0..<4 { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }
    }

    static func replies(in view: NSView) -> [ConversationResponseViewport] {
        (view as? ConversationResponseViewport).map { [$0] } ?? view.subviews.flatMap(replies)
    }

    static func main() {
        _ = NSApplication.shared
        let reader = Reader()
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 760, height: 600), styleMask: .titled, backing: .buffered, defer: false)
        let panel = ChatPanelContainer<Transcript, Int, NSObject>(frame: NSRect(x: 0, y: 0, width: 760, height: 600))
        window.contentView!.addSubview(panel)
        panel.show("chat", 0, makeActions: NSObject.init, updateActions: { _ in }) { _, _ in Transcript(reader: reader) }
        func settle() {
            panel.layoutSubtreeIfNeeded()
            drain()
            panel.layoutSubtreeIfNeeded()
        }
        func resize(_ width: CGFloat) {
            panel.setFrameSize(NSSize(width: width, height: 600))
            settle()
        }
        settle()
        let host = panel.subviews[0]
        func find(_ view: NSView) -> NSScrollView? { (view as? NSScrollView) ?? view.subviews.lazy.compactMap(find).first }
        let scrollView = find(host)!, clip = scrollView.contentView

        // The middle of a reply: the line there stays, and going back goes back to the same offset.
        let reply = replies(in: scrollView.documentView!)[5]
        reader.position.scrollTo(y: reply.convert(reply.bounds, to: scrollView.documentView).midY)
        settle()
        let offset = clip.bounds.minY
        let layout = reply.textView.layoutManager!
        func character(at y: CGFloat, x: CGFloat = 0) -> Int {
            let point = NSPoint(x: x, y: offset + y - reply.convert(reply.bounds, to: scrollView.documentView).minY)
            return layout.characterIndexForGlyph(at: layout.glyphIndex(for: point, in: reply.textView.textContainer!))
        }
        func top(of character: Int) -> CGFloat {
            let line = layout.lineFragmentRect(forGlyphAt: layout.glyphIndexForCharacter(at: character), effectiveRange: nil)
            return reply.convert(line.origin, to: clip).y - clip.bounds.minY
        }
        let first = character(at: ConversationMetrics.topInset)
        func top() -> CGFloat { top(of: first) }
        let before = top()
        for width in [430, 500, 380, 760] as [CGFloat] {
            resize(width)
            precondition(abs(top() - before) <= 1, "At \(width) the line moved from \(before) to \(top())")
            precondition(width == 760 || abs(clip.bounds.minY - offset) > 100, "The text did not wrap again")
        }
        precondition(abs(clip.bounds.minY - offset) <= 1, "Back at \(clip.bounds.minY), not \(offset)")

        // A link clicked further down, at the end of a long line, stays at its height.
        let clicked = character(at: 140, x: 700), link = top(of: clicked)
        NSApp.postEvent(NSEvent.mouseEvent(with: .leftMouseUp, location: clip.convert(NSPoint(x: 700, y: offset + 140), to: nil),
                                           modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil,
                                           eventNumber: 1, clickCount: 1, pressure: 0)!, atStart: true)
        precondition(NSApp.nextEvent(matching: .leftMouseUp, until: nil, inMode: .default, dequeue: true) != nil)
        panel.setFrameSize(NSSize(width: 430, height: 600))
        panel.layoutSubtreeIfNeeded()
        precondition(abs(top(of: clicked) - link) <= 1, "The clicked line moved from \(link) to \(top(of: clicked))")
        precondition(abs(top() - before) > 10, "The text above the click did not wrap again")
        // Any later event: the click is over.
        NSApp.postEvent(NSEvent.otherEvent(with: .applicationDefined, location: .zero, modifierFlags: [], timestamp: 0,
                                           windowNumber: 0, context: nil, subtype: 0, data1: 0, data2: 0)!, atStart: true)
        _ = NSApp.nextEvent(matching: .applicationDefined, until: nil, inMode: .default, dequeue: true)
        resize(760)
        precondition(abs(clip.bounds.minY - offset) <= 1, "Back from the click at \(clip.bounds.minY), not \(offset)")

        // Covered, it waits as it is, and shows the same place: the reader is still at what they clicked.
        panel.cover(true)
        resize(430)
        precondition(host.isHidden)
        panel.cover(false)
        settle()
        precondition(!host.isHidden && abs(top(of: clicked) - link) <= 1, "Covered, the line moved to \(top(of: clicked))")
        resize(760)

        // At the end, the end stays.
        reader.follows = true
        reader.position.scrollTo(edge: .bottom)
        settle()
        resize(430)
        precondition(abs(clip.documentRect.maxY - clip.bounds.maxY) <= 1, "The end is \(clip.documentRect.maxY - clip.bounds.maxY) below")
        precondition(panel.subviews == [host], "The chat was made again")
        window.contentView = nil
        print("Reading place checks passed")
    }
}
