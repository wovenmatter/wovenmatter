import AppKit
import SwiftUI

extension EnvironmentValues {
    /// The window's actions for the panel this view is in. One object for the
    /// panel's life: a view reading it is not drawn again when the window's
    /// closures change, as it would be for a closure it read itself.
    @Entry var chatPanelWindowActions: ChatPanelWindowActions? = nil
    /// Whether the panel hierarchy this view is in shows, or is kept hidden.
    @Entry var chatPanelPresence: ChatPanelPresence? = nil
}

/// Whether one panel hierarchy shows, or is kept hidden (`ChatPanelContainer`).
/// Read when something happens, never by a body: a kept hierarchy is not
/// drawn again for being hidden or shown.
@MainActor final class ChatPanelPresence {
    fileprivate(set) var isShown = true
}

/// What a panel's hierarchy needs from the window's, through one box that each
/// pass of the window refreshes: the window's closures change on every pass,
/// and a panel must not be rebuilt for that.
@MainActor final class ChatPanelWindowActions {
    var openDocumentPreview: (@MainActor (URL, String?) -> Void)?
    var openWorkspaceConversation: (String) -> Void = { _ in }
    var forkWorkspaceConversation: (ConversationForkRequest) -> Void = { _ in }
    /// Where the window opens a link clicked in the panel.
    var openURL: OpenURLAction?
    /// Moves the active panel with Command and an arrow key; false when there is nowhere to move.
    var navigate: (ChatPanelDirection) -> Bool = { _ in false }

    /// One action for the panel's life that opens a link as the window's
    /// newest `openURL` does. SwiftUI calls it on the main thread.
    private(set) lazy var forwardedOpenURL = OpenURLAction { [weak self] url in
        MainActor.assumeIsolated {
            guard let openURL = self?.openURL else { return .systemAction }
            openURL(url)
            return .handled
        }
    }
    /// One closure for the panel's life that calls the newest
    /// `openDocumentPreview`, for the panel's environment: one made on each
    /// pass would change the environment of everything in the panel.
    private(set) lazy var forwardedOpenDocumentPreview: @MainActor (URL, String?) -> Void = { [weak self] url, identity in
        self?.openDocumentPreview?(url, identity)
    }
    /// One closure for the panel's life that calls the newest `openWorkspaceConversation`.
    /// SwiftUI calls it on the main thread.
    private(set) lazy var forwardedOpenWorkspaceConversation: (String) -> Void = { [weak self] id in
        MainActor.assumeIsolated { self?.openWorkspaceConversation(id) }
    }
    /// One closure for the panel's life that calls the newest `forkWorkspaceConversation`.
    /// SwiftUI calls it on the main thread.
    private(set) lazy var forwardedForkWorkspaceConversation: (ConversationForkRequest) -> Void = { [weak self] request in
        MainActor.assumeIsolated { self?.forkWorkspaceConversation(request) }
    }
    /// One action for the panel's life for Command and an arrow key: key
    /// handlers are part of the environment of what is inside them.
    private(set) lazy var navigationKeyAction: (KeyPress) -> KeyPress.Result = { [weak self] press in
        MainActor.assumeIsolated { ChatPanelDirection.handle(press) { self?.navigate($0) ?? false } }
    }

    /// `navigationKeyAction`, after making `navigate` the one it calls.
    func navigationKeyAction(navigating navigate: @escaping (ChatPanelDirection) -> Bool) -> (KeyPress) -> KeyPress.Result {
        self.navigate = navigate
        return navigationKeyAction
    }
}

extension ChatPanelDirection {
    /// The keys that, with Command, move between panels.
    static let arrowKeys: Set<KeyEquivalent> = [.leftArrow, .rightArrow, .upArrow, .downArrow]

    /// Command and an arrow key move between panels, where `navigate` can.
    @MainActor static func handle(_ press: KeyPress, navigate: (ChatPanelDirection) -> Bool) -> KeyPress.Result {
        let direction: ChatPanelDirection? = switch press.key {
        case .leftArrow: .left
        case .rightArrow: .right
        case .upArrow: .up
        case .downArrow: .down
        default: nil
        }
        guard press.modifiers == .command, let direction, navigate(direction) else { return .ignored }
        return .handled
    }
}

/// Where each panel opens a link clicked in it: one action for each panel's
/// life that calls the newest pass's. The environment a panel is in reaches
/// every hierarchy it holds, kept ones too, each time it changes, and an
/// action made on every pass is a change on every pass.
@MainActor final class ChatPanelLinkActions {
    private var open: [ChatPanelID: (URL) -> OpenURLAction.Result] = [:]
    private var actions: [ChatPanelID: OpenURLAction] = [:]

    func action(for panelID: ChatPanelID, _ open: @escaping (URL) -> OpenURLAction.Result) -> OpenURLAction {
        self.open[panelID] = open
        if let action = actions[panelID] { return action }
        // SwiftUI calls it on the main thread.
        let action = OpenURLAction { [weak self] url in
            MainActor.assumeIsolated { self?.open[panelID]?(url) ?? .systemAction }
        }
        actions[panelID] = action
        return action
    }

    /// Lets go of the closures, which hold the surface that holds this box.
    func forget() { open = [:] }
}

/// A chat panel in a SwiftUI hierarchy of its own, in a hosting view of its
/// own. A window holds up to five long transcripts; in one hierarchy, each
/// scrolled frame lays out and hit-tests all of them. Here, scrolling a panel
/// updates that panel's hierarchy only.
///
/// The panel is made again only when `inputs` change. Everything else it
/// needs reaches it through `actions`, a box made once for the panel's
/// hierarchy and given the newest closures on every pass while it shows, so a
/// closure never acts on a past pass: the content must take its values from
/// `inputs` and its closures from `actions`, nothing else. Its size comes
/// from the window's layout only.
///
/// When what it shows changes (`keptAs`, such as the chat), the hierarchy of
/// what it showed is kept, hidden, for the few shown last, with its own
/// action box still acting for what it showed: showing one of them again
/// shows it as it was, already made and laid out, instead of making it again.
/// Hidden, they are not laid out. Once the panels keep as many as they may,
/// a chat not kept takes over the one this panel kept longest ago.
struct ChatPanelHost<Inputs: Equatable, Actions: AnyObject, Content: View>: NSViewRepresentable {
    let inputs: Inputs
    /// What the panel's hierarchy is kept for; nil keeps none.
    var keptAs: AnyHashable? = nil
    /// What the panel is about to show, made ready below what shows and kept
    /// as it is kept, so showing it next is showing a kept hierarchy.
    var prepared: (key: AnyHashable, inputs: Inputs)? = nil
    /// Makes an action box, once for each hierarchy.
    let makeActions: () -> Actions
    /// Gives a hierarchy's box this pass's closures, for the inputs it is made from.
    let updateActions: (Actions, Inputs) -> Void
    let navigate: (ChatPanelDirection) -> Bool
    @ViewBuilder let content: (Inputs, Actions) -> Content

    @Environment(\.wovenTheme) private var theme
    @Environment(\.workspaceApplicationModel) private var model
    @Environment(\.openDocumentPreview) private var openDocumentPreview
    @Environment(\.openWorkspaceConversation) private var openWorkspaceConversation
    @Environment(\.forkWorkspaceConversation) private var forkWorkspaceConversation
    @Environment(\.openURL) private var openURL
    @Environment(\.isEnabled) private var isEnabled

    /// What the panel is made from: a change in any of it makes the panel again.
    struct Shown: Equatable {
        let inputs: Inputs
        let theme: WovenTheme
        let previewsDocuments: Bool
        let isEnabled: Bool
    }

    typealias Container = ChatPanelContainer<ChatPanelRoot<Content>, Shown, Actions>

    @MainActor final class Coordinator {
        let window = ChatPanelWindowActions()
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> Container {
        let container = Container()
        updateNSView(container, context: context)
        return container
    }

    func updateNSView(_ container: Container, context: Context) {
        let window = context.coordinator.window
        window.openDocumentPreview = openDocumentPreview
        window.openWorkspaceConversation = openWorkspaceConversation
        window.forkWorkspaceConversation = forkWorkspaceConversation
        window.openURL = openURL
        window.navigate = navigate
        container.show(keptAs, shown, makeActions: makeActions,
                       updateActions: { updateActions($0, inputs) }) { actions, presence in
            root(inputs, actions, presence: presence, window: window)
        }
        if let prepared {
            // Its box acts for what it is made from, as a kept one does, until it shows.
            container.prepare(prepared.key, shown(prepared.inputs), makeActions: makeActions,
                              updateActions: { updateActions($0, prepared.inputs) }) { actions, presence in
                root(prepared.inputs, actions, presence: presence, window: window)
            }
        } else {
            container.endPreparing()
        }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: Container, context: Context) -> CGSize? {
        // Whatever it is offered, never what its content would like.
        CGSize(width: proposal.width ?? 10, height: proposal.height ?? 10)
    }

    private var shown: Shown { shown(inputs) }

    private func shown(_ inputs: Inputs) -> Shown {
        Shown(inputs: inputs, theme: theme, previewsDocuments: openDocumentPreview != nil, isEnabled: isEnabled)
    }

    private func root(_ inputs: Inputs, _ actions: Actions, presence: ChatPanelPresence,
                      window: ChatPanelWindowActions) -> ChatPanelRoot<Content> {
        let shown = shown(inputs)
        return ChatPanelRoot(content: content(inputs, actions), theme: shown.theme, model: model,
                             previewsDocuments: shown.previewsDocuments, isEnabled: shown.isEnabled, window: window,
                             presence: presence)
    }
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
                current.host.isHidden = true
                current.presence.isShown = false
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

    /// Gives the keyboard to the first editable text in `host`, once it is laid out.
    private func giveKeyboard(to host: NSView) {
        DispatchQueue.main.async { [weak self, weak host] in
            guard let self, let host, host.superview === self, let window = host.window,
                  let text = Self.editableText(in: host) else { return }
            window.makeFirstResponder(text)
        }
    }

    private static func editableText(in view: NSView) -> NSTextView? {
        if let text = view as? NSTextView, text.isEditable { return text }
        for subview in view.subviews {
            if let text = editableText(in: subview) { return text }
        }
        return nil
    }
}

/// A panel's hosting view. Transparent, while it is made ready below what
/// shows, it takes no clicks: they go to what shows.
///
/// Hidden, it is not laid out: the window would otherwise lay out every
/// kept hierarchy each time something they all read changes, such as the
/// chat chosen. What changed meanwhile is laid out once, when it shows again.
final class ChatPanelHostingView<Root: View>: NSHostingView<Root> {
    /// A layout was asked for while it was hidden.
    private var owesLayout = false

    override func hitTest(_ point: NSPoint) -> NSView? {
        alphaValue == 0 ? nil : super.hitTest(point)
    }

    override func layout() {
        guard isHidden else { return super.layout() }
        owesLayout = true
        #if DEBUG
        DebugBenchmark.shared.hiddenPanelLayoutPassed()
        #endif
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

/// A panel's hierarchy: the panel, with what the window's hierarchy gives
/// everything inside it set again here, since those values do not cross a
/// hosting view on their own. Each change to the environment around the
/// panel still reaches every hierarchy it holds (`ChatPanelLinkActions`).
/// Values set inside the panel stay inside it.
struct ChatPanelRoot<Content: View>: View {
    let content: Content
    let theme: WovenTheme
    let model: ApplicationModel?
    let previewsDocuments: Bool
    let isEnabled: Bool
    let window: ChatPanelWindowActions
    let presence: ChatPanelPresence

    var body: some View {
        content
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            // Command and an arrow key move between panels from inside one, as from the window.
            .onKeyPress(keys: ChatPanelDirection.arrowKeys, phases: .down, action: window.navigationKeyAction)
            .environment(\.openDocumentPreview, previewsDocuments ? window.forwardedOpenDocumentPreview : nil)
            .environment(\.openWorkspaceConversation, window.forwardedOpenWorkspaceConversation)
            .environment(\.forkWorkspaceConversation, window.forwardedForkWorkspaceConversation)
            // Links open where the window opens them, beside the panel they came from.
            .environment(\.openURL, window.forwardedOpenURL)
            .environment(\.workspaceApplicationModel, model)
            // The synced settings, such as which logo an agent shows.
            .environment(model?.settings)
            .environment(\.chatPanelWindowActions, window)
            .environment(\.chatPanelPresence, presence)
            .environment(\.wovenTheme, theme)
            .disabled(!isEnabled)
            .scrollIndicators(.never)
            .toggleStyle(CompactSwitchToggleStyle())
            .tint(WovenPalette.primary)
            .foregroundStyle(WovenPalette.foreground)
    }
}

/// Lays out the chat panels and the dividers between them: the first panel
/// on the left half, the others in rows on the right half. The panels come
/// first, in `ChatPanelState.panels` order, then the dividers. Each panel
/// keeps its place in the hierarchy whatever row it moves to.
struct ChatPanelGridLayout: Layout {
    /// How many panels each row on the right holds; none for the first panel alone.
    let rows: [Int]

    static func dividerCount(rows: [Int]) -> Int {
        rows.isEmpty ? 0 : 1 + (rows.count - 1) + rows.reduce(0) { $0 + max(0, $1 - 1) }
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        proposal.replacingUnspecifiedDimensions()
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let (panels, dividers) = frames(in: bounds)
        for (subview, frame) in zip(subviews, panels + dividers) {
            subview.place(at: frame.origin, anchor: .topLeading, proposal: ProposedViewSize(frame.size))
        }
    }

    /// The panels' frames in `ChatPanelState.panels` order, and the dividers'.
    func frames(in bounds: CGRect) -> (panels: [CGRect], dividers: [CGRect]) {
        guard !rows.isEmpty else { return ([bounds], []) }
        let thickness = ChatPanelMetrics.dividerThickness
        let half = max(0, (bounds.width - thickness) / 2)
        var panels = [CGRect(x: bounds.minX, y: bounds.minY, width: half, height: bounds.height)]
        var dividers = [CGRect(x: bounds.minX + half, y: bounds.minY, width: thickness, height: bounds.height)]
        let right = bounds.minX + half + thickness
        let rowHeight = max(0, (bounds.height - thickness * CGFloat(rows.count - 1)) / CGFloat(rows.count))
        for (rowIndex, count) in rows.enumerated() {
            let y = bounds.minY + CGFloat(rowIndex) * (rowHeight + thickness)
            if rowIndex > 0 {
                dividers.append(CGRect(x: right, y: y - thickness, width: half, height: thickness))
            }
            let columnWidth = max(0, (half - thickness * CGFloat(count - 1)) / CGFloat(count))
            for column in 0..<count {
                let x = right + CGFloat(column) * (columnWidth + thickness)
                panels.append(CGRect(x: x, y: y, width: columnWidth, height: rowHeight))
                if column > 0 {
                    dividers.append(CGRect(x: x - thickness, y: y, width: thickness, height: rowHeight))
                }
            }
        }
        return (panels, dividers)
    }
}

/// What a chat panel shows: a panel is made again only when this changes.
struct ConversationPanelInputs: Equatable {
    let panelID: ChatPanelID
    let agent: WorkspaceAgent?
    let conversation: WorkspaceConversationRecord?
    let startingAgent: WorkspaceAgent?
    let startingFolderID: String?
    let newChat: NewChatPresentation?
    let attachedNoteTitle: String?
    let draft: String
    let attachments: [AgentMessageAttachmentDraft]
    let citations: [ConversationCitation]
    let sendInProgress: Bool
    let startsComposerCollapsed: Bool
    let showsClosePanel: Bool
    let showsAddPanel: Bool
    let focusRequestGeneration: Int?
    let isActivePanel: Bool
}

extension WorkspaceConversationRecord {
    /// The record as a chat panel reads it, without what only the lists show:
    /// the latest message's preview and time, and whether it is unread. They
    /// change with each reply of a running turn, which must not make the
    /// panel again, nor a kept one again when it shows.
    var asPanelReadsIt: WorkspaceConversationRecord {
        var record = self
        record.lastMessagePreview = nil
        record.lastMessageAt = nil
        record.unread = false
        return record
    }
}

/// A chat panel's actions, given the window's newest closures on every pass.
@MainActor final class ConversationPanelActions {
    var draft: Binding<String> = .constant("")
    /// One binding for the panel's life that reads and writes the newest `draft`.
    /// SwiftUI reads and writes a binding on the main thread. A write that
    /// comes after the panel's hierarchy is let go goes nowhere.
    private(set) lazy var forwardedDraft = Binding<String>(
        get: { [weak self] in MainActor.assumeIsolated { self?.draft.wrappedValue ?? "" } },
        set: { [weak self] text in MainActor.assumeIsolated { self?.draft.wrappedValue = text } })
    var activate: () -> Void = {}
    var close: () -> Void = {}
    var add: () -> Void = {}
    var send: () -> Void = {}
    var attachmentAction: (ComposerAttachmentAction) -> Void = { _ in }
    var removeAttachment: (String) -> Void = { _ in }
    var cite: (ConversationCitation) -> Void = { _ in }
    var changeCitation: (String, ConversationCitation?) -> Void = { _, _ in }
    var dropFiles: ([URL]) -> Bool = { _ in false }
    var commandNavigation: (ComposerNavigationDirection) -> Bool = { _ in false }
}

/// What a bot panel shows: a panel is made again only when this changes.
struct BotPanelInputs: Equatable {
    let panelID: ChatPanelID
    let target: BotTarget
    let isActive: Bool
    let context: String?
    let headerInsets: BotHeaderInsets
    let focusGeneration: Int?
    let startsComposerCollapsed: Bool
    let showsClosePanel: Bool
    let showsAddPanel: Bool
}

/// A bot panel's actions, given the window's newest closures on every pass.
@MainActor final class BotPanelActions {
    var activate: () -> Void = {}
    var close: () -> Void = {}
    var add: () -> Void = {}
    var route: (BotTarget) -> Void = { _ in }
    var openSettings: () -> Void = {}
    var openConnections: () -> Void = {}
    var openProfiles: () -> Void = {}
}
