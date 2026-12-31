import AppKit
import SwiftUI

/// Whether one panel hierarchy shows, or is kept hidden (`ChatPanelContainer`).
/// Only the history loader at the top observes this. Showing or hiding a
/// kept panel must not redraw the transcript or its rows.
@MainActor @Observable final class ChatPanelPresence {
    fileprivate(set) var isShown = true
}

/// A panel's hosting view, and those of what it showed last, kept hidden
/// until shown again.
final class ChatPanelContainer<Root: View, Shown: Equatable, Actions: AnyObject>: NSView {
    private struct Hosted {
        var key: AnyHashable?
        let host: ChatPanelHostingView<Root>
        let actions: Actions
        let presence: ChatPanelPresence
        var shown: Shown
        /// When it last began to show.
        var since: CFTimeInterval = 0
        /// Made for what it shows as that was chosen, not kept from before:
        /// only such a hierarchy is passed on to what is chosen next.
        var fresh = false
    }

    /// A chat shown for less than this was passed on the way to another.
    private static var glance: CFTimeInterval { 0.3 }

    private var current: Hosted?
    /// Those kept, the one shown most recently first.
    private var keptHosts: [Hosted] = []
    /// The kept one being made ready to show: in the window but transparent,
    /// so the window lays it out and draws it, as it does what shows.
    private var preparedKey: AnyHashable?

    override var isFlipped: Bool { true }

    /// Shows what `key` names, made from `shown`: its kept hierarchy, made
    /// again only when `shown` changed, or a new one. Only the shown
    /// hierarchy's action box is given this pass's closures.
    func show(_ key: AnyHashable?, _ shown: Shown, makeActions: () -> Actions, updateActions: (Actions) -> Void,
              root: (Actions, ChatPanelPresence) -> Root) {
        if var current, current.key == key {
            updateActions(current.actions)
            if current.shown != shown {
                current.host.rootView = root(current.actions, current.presence)
                current.shown = shown
                self.current = current
            }
            return
        }
        // Taken from those kept before what showed joins them: past the
        // limit, its joining would let go of the one kept longest ago.
        let keptIndex = key.flatMap { key in keptHosts.firstIndex { $0.key == key } }
        let taken = keptIndex.map { keptHosts.remove(at: $0) }
        if taken != nil, let key { ChatPanelKeeping.taken(key, by: self) }
        // A chat shown only a moment, clicked through on the way to another,
        // is not kept: what shows next takes over its hierarchy, so clicking
        // down a list changes what one hierarchy shows, as a chat changing in
        // place does, instead of making a whole panel for each chat. A chat
        // kept from before keeps its own.
        if taken == nil, key != nil, var passed = current, passed.key != nil, passed.fresh,
           CACurrentMediaTime() - passed.since < Self.glance {
            passed.key = key
            updateActions(passed.actions)
            passed.host.rootView = root(passed.actions, passed.presence)
            passed.shown = shown
            passed.since = CACurrentMediaTime()
            current = passed
            return
        }
        // Taken, like a kept one, before what showed joins those kept.
        let recycled = taken == nil && key != nil ? recycle() : nil
        // The keyboard stays in the panel: the editable text of what shows next takes it.
        let hadKeyboard = current.map { holdsKeyboard($0.host) } ?? false
        if let current {
            if let key = current.key {
                // Hidden, not taken out of the window: putting it back in the window would cost more than a frame.
                current.presence.isShown = false
                current.host.isHidden = true
                if holdsKeyboard(current.host) { window?.makeFirstResponder(nil) }
                // A hidden panel keeps the size it had until it shows again.
                current.host.autoresizingMask = []
                keptHosts.insert(current, at: 0)
                ChatPanelKeeping.kept(key, by: self) { [weak self] in self?.letGo(key) }
            } else {
                current.host.removeFromSuperview()
            }
        }
        var next: Hosted
        if let taken {
            next = taken
            next.fresh = false
            updateActions(next.actions)
            if next.shown != shown {
                next.host.rootView = root(next.actions, next.presence)
                next.shown = shown
                #if DEBUG
                DebugBenchmark.shared.panelMadeAgain()
                #endif
            }
            next.host.frame = bounds
            next.host.autoresizingMask = [.width, .height]
            next.host.isHidden = false
            next.host.alphaValue = 1
            next.presence.isShown = true
            if preparedKey == key { preparedKey = nil }
        } else if var recycled {
            recycled.key = key
            recycled.fresh = true
            updateActions(recycled.actions)
            // Shown before it is given the chat: a chat changing in place reads whether it shows.
            recycled.presence.isShown = true
            recycled.host.rootView = root(recycled.actions, recycled.presence)
            recycled.shown = shown
            recycled.host.frame = bounds
            recycled.host.autoresizingMask = [.width, .height]
            recycled.host.isHidden = false
            recycled.host.alphaValue = 1
            next = recycled
        } else {
            let actions = makeActions()
            updateActions(actions)
            let presence = ChatPanelPresence()
            let host = makeHost(root(actions, presence))
            host.autoresizingMask = [.width, .height]
            addSubview(host)
            next = Hosted(key: key, host: host, actions: actions, presence: presence, shown: shown, fresh: true)
        }
        next.since = CACurrentMediaTime()
        current = next
        if hadKeyboard { giveKeyboard(to: next.host) }
        #if DEBUG
        if keptIndex != nil, let key, next.host.window != nil { DebugBenchmark.shared.panelShownAgain(key) }
        #endif
    }

    /// Hides what shows while something else fills the panel's place, as a
    /// kept hierarchy is hidden: it is not laid out until it shows again.
    func cover(_ covered: Bool) {
        guard let current, current.host.isHidden != covered else { return }
        if covered, holdsKeyboard(current.host) { window?.makeFirstResponder(nil) }
        current.presence.isShown = !covered
        current.host.isHidden = covered
    }

    /// Makes what `key` names ready to show, from `shown`, unless it shows:
    /// its kept hierarchy, or a new one kept as one. Until it shows it is in
    /// the window, transparent and below what shows: a hidden hierarchy is
    /// neither laid out nor drawn, and showing it would do both at once.
    func prepare(_ key: AnyHashable, _ shown: Shown, makeActions: () -> Actions, updateActions: (Actions) -> Void,
                 root: (Actions, ChatPanelPresence) -> Root) {
        guard current?.key != key else { return }
        if preparedKey != key {
            endPreparing()
            preparedKey = key
        }
        if let index = keptHosts.firstIndex(where: { $0.key == key }) {
            if keptHosts[index].shown != shown {
                keptHosts[index].host.rootView = root(keptHosts[index].actions, keptHosts[index].presence)
                keptHosts[index].shown = shown
            }
            let host = keptHosts[index].host
            guard host.isHidden else { return }
            host.alphaValue = 0
            host.frame = bounds
            host.autoresizingMask = [.width, .height]
            host.isHidden = false
            return
        }
        if var recycled = recycle() {
            // Transparent and taking no clicks, it can stay where it is among the panel's hierarchies.
            recycled.key = key
            recycled.fresh = false
            updateActions(recycled.actions)
            recycled.host.rootView = root(recycled.actions, recycled.presence)
            recycled.shown = shown
            recycled.host.alphaValue = 0
            recycled.host.frame = bounds
            recycled.host.autoresizingMask = [.width, .height]
            recycled.host.isHidden = false
            keptHosts.insert(recycled, at: 0)
        } else {
            let actions = makeActions()
            updateActions(actions)
            let presence = ChatPanelPresence()
            presence.isShown = false
            let host = makeHost(root(actions, presence))
            host.alphaValue = 0
            host.autoresizingMask = [.width, .height]
            addSubview(host, positioned: .below, relativeTo: current?.host)
            keptHosts.insert(Hosted(key: key, host: host, actions: actions, presence: presence, shown: shown), at: 0)
        }
        ChatPanelKeeping.kept(key, by: self) { [weak self] in self?.letGo(key) }
    }

    /// The hierarchy this panel kept longest ago, taken from those kept, once
    /// all panels together keep as many as they may. A chat not kept takes
    /// it over in place, as a chat changes in a panel that keeps none,
    /// instead of a whole hierarchy being made for it and that one taken apart.
    private func recycle() -> Hosted? {
        guard ChatPanelKeeping.isFull,
              let index = keptHosts.lastIndex(where: { $0.key != preparedKey }) else { return nil }
        let recycled = keptHosts.remove(at: index)
        if let key = recycled.key { ChatPanelKeeping.taken(key, by: self) }
        return recycled
    }

    /// Nothing is made ready any more: what was is kept hidden as any other,
    /// unless it shows by the end of this turn of the run loop (letting go of
    /// a row ends its press just before its chat is chosen).
    func endPreparing() {
        guard let key = preparedKey else { return }
        preparedKey = nil
        DispatchQueue.main.async { [weak self] in
            guard let self, preparedKey != key, current?.key != key,
                  let host = keptHosts.first(where: { $0.key == key })?.host else { return }
            host.isHidden = true
            host.alphaValue = 1
            host.autoresizingMask = []
        }
    }

    private func makeHost(_ root: Root) -> ChatPanelHostingView<Root> {
        let host = ChatPanelHostingView(rootView: root)
        // The window's layout sizes the panel; its content never sizes the window's layout.
        host.sizingOptions = []
        // The window's layout has already placed the panel within the safe area.
        host.safeAreaRegions = []
        host.frame = bounds
        return host
    }

    private func letGo(_ key: AnyHashable) {
        guard let index = keptHosts.firstIndex(where: { $0.key == key }) else { return }
        keptHosts.remove(at: index).host.removeFromSuperview()
    }

    private func holdsKeyboard(_ host: NSView) -> Bool {
        (window?.firstResponder as? NSView)?.isDescendant(of: host) == true
    }

    /// Transfer once, unless the person has already moved the keyboard elsewhere.
    private func giveKeyboard(to host: NSView) {
        guard let window = host.window else { return }
        let previous = window.firstResponder
        DispatchQueue.main.async { [weak self, weak host, weak window, weak previous] in
            // Another chat may already be showing. A kept host is still a
            // subview, and AppKit will let its hidden editor take the keyboard.
            guard let self, let host, self.current?.host === host,
                  let window, host.window === window, window.firstResponder === previous,
                  let text = Self.composer(in: host) else { return }
            ComposerFocus.takeKeyboard(text, in: window)
        }
    }

    private static func composer(in view: NSView) -> ComposerNativeTextView? {
        guard !view.isHidden else { return nil }
        if let text = view as? ComposerNativeTextView, text.isEditable { return text }
        for subview in view.subviews {
            if let text = composer(in: subview) { return text }
        }
        return nil
    }
}

/// A view that keeps something in place as its panel's width changes.
@MainActor protocol ChatPanelWidthObserver: NSView {
    /// Everything is still laid out for the width before.
    func panelWidthWillChange()
    /// After each layout that follows the change, until the end of that turn
    /// of the run loop. Whether it moved something, to be laid out again.
    func panelLaidOut() -> Bool
}

/// Holds the views to tell, weakly: each adds itself when it joins the panel.
@MainActor protocol ChatPanelWidthHost: NSView {
    var widthObservers: NSHashTable<NSView> { get }
}

/// A panel's hosting view. Transparent, while it is made ready below what
/// shows, it takes no clicks: they go to what shows.
///
/// Hidden, it is not laid out: the window would otherwise lay out every
/// kept hierarchy each time something they all read changes, such as the
/// chat chosen. What changed meanwhile is laid out once, when it shows again.
///
/// Views in it that keep the reader's place are told as its width changes.
final class ChatPanelHostingView<Root: View>: NSHostingView<Root>, ChatPanelWidthHost {
    let widthObservers = NSHashTable<NSView>.weakObjects()
    /// The width changed, and the observers are told of the layouts for it:
    /// no other layout, such as a scrolled frame's, asks them anything.
    private var isWidthNew = false
    private var isWidthSettling = false

    /// A layout was asked for while it was hidden.
    private var owesLayout = false

    override func hitTest(_ point: NSPoint) -> NSView? {
        alphaValue == 0 ? nil : super.hitTest(point)
    }

    override func setFrameSize(_ newSize: NSSize) {
        if newSize.width != frame.width {
            tellObservers { $0.panelWidthWillChange() }
            isWidthNew = true
        }
        super.setFrameSize(newSize)
    }

    override func layout() {
        guard isHidden else {
            super.layout()
            if isWidthNew { widthLaidOut() }
            return
        }
        owesLayout = true
        #if DEBUG
        DebugBenchmark.shared.hiddenPanelLayoutPassed()
        #endif
    }

    private func widthLaidOut() {
        var moved = false
        tellObservers { if $0.panelLaidOut() { moved = true } }
        // What they moved is laid out in this pass too: a frame later it
        // would show as a jump, and the next step of an animated width would
        // come before it.
        if moved { super.layout() }
        guard !isWidthSettling else { return }
        // One layout can ask for another in the same turn.
        isWidthSettling = true
        DispatchQueue.main.async { [weak self] in
            self?.isWidthNew = false
            self?.isWidthSettling = false
        }
    }

    private func tellObservers(_ tell: (any ChatPanelWidthObserver) -> Void) {
        for case let observer as any ChatPanelWidthObserver in widthObservers.allObjects { tell(observer) }
    }

    /// Shown again: laid out now if it was asked to be while hidden.
    override func viewDidUnhide() {
        super.viewDidUnhide()
        guard owesLayout else { return }
        owesLayout = false
        needsLayout = true
    }
}

/// The hierarchies every panel keeps, the one kept longest ago first: past
/// the limit, the oldest is let go, whichever panel kept it.
@MainActor enum ChatPanelKeeping {
    private static let limit = 16
    private struct Kept {
        /// A closed panel's hierarchies went with it.
        weak var owner: AnyObject?
        let key: AnyHashable
        let letGo: () -> Void
    }
    private static var kept: [Kept] = []

    static func kept(_ key: AnyHashable, by owner: AnyObject, letGo: @escaping () -> Void) {
        kept.removeAll { $0.owner == nil }
        kept.append(Kept(owner: owner, key: key, letGo: letGo))
        while kept.count > limit { kept.removeFirst().letGo() }
    }

    static func taken(_ key: AnyHashable, by owner: AnyObject) {
        kept.removeAll { $0.owner === owner && $0.key == key }
    }

    /// All panels together keep as many as they may.
    static var isFull: Bool {
        kept.removeAll { $0.owner == nil }
        return kept.count >= limit
    }
}
