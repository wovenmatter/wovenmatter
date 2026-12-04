import AppKit
import SwiftUI

extension EnvironmentValues {
    /// The window's actions for the panel this view is in. One object for the
    /// panel's life: a view reading it is not drawn again when the window's
    /// closures change, as it would be for a closure it read itself.
    @Entry var chatPanelWindowActions: ChatPanelWindowActions? = nil
}

/// What a panel's hierarchy needs from the window's, through one box that each
/// pass of the window refreshes: the window's closures change on every pass,
/// and a panel must not be rebuilt for that.
@MainActor final class ChatPanelWindowActions {
    var openDocumentPreview: (@MainActor (URL, String?) -> Void)?
    var openWorkspaceConversation: (String) -> Void = { _ in }
    /// Moves the active panel with Command and an arrow key; false when there is nowhere to move.
    var navigate: (ChatPanelDirection) -> Bool = { _ in false }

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
struct ChatPanelHost<Inputs: Equatable, Actions: AnyObject, Content: View>: NSViewRepresentable {
    let inputs: Inputs
    /// What the panel's hierarchy is kept for; nil keeps none.
    var keptAs: AnyHashable? = nil
    /// Makes an action box, once for each hierarchy.
    let makeActions: () -> Actions
    /// Gives the shown hierarchy's box this pass's closures.
    let updateActions: (Actions) -> Void
    let navigate: (ChatPanelDirection) -> Bool
    @ViewBuilder let content: (Inputs, Actions) -> Content

    @Environment(\.wovenTheme) private var theme
    @Environment(\.workspaceApplicationModel) private var model
    @Environment(\.openDocumentPreview) private var openDocumentPreview
    @Environment(\.openWorkspaceConversation) private var openWorkspaceConversation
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
        window.navigate = navigate
        container.show(keptAs, shown, makeActions: makeActions, updateActions: updateActions) { actions in
            root(actions, window: window)
        }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: Container, context: Context) -> CGSize? {
        // Whatever it is offered, never what its content would like.
        CGSize(width: proposal.width ?? 10, height: proposal.height ?? 10)
    }

    private var shown: Shown {
        Shown(inputs: inputs, theme: theme, previewsDocuments: openDocumentPreview != nil, isEnabled: isEnabled)
    }

    private func root(_ actions: Actions, window: ChatPanelWindowActions) -> ChatPanelRoot<Content> {
        let shown = self.shown
        return ChatPanelRoot(content: content(inputs, actions), theme: shown.theme, model: model,
                             previewsDocuments: shown.previewsDocuments, isEnabled: shown.isEnabled, window: window)
    }
}

/// A panel's hosting view, and those of what it showed last, kept hidden
/// until shown again.
final class ChatPanelContainer<Root: View, Shown: Equatable, Actions: AnyObject>: NSView {
    private struct Hosted {
        let key: AnyHashable?
        let host: NSHostingView<Root>
        let actions: Actions
        var shown: Shown
    }

    private var current: Hosted?
    /// Those kept, the one shown most recently first.
    private var keptHosts: [Hosted] = []

    override var isFlipped: Bool { true }

    /// Shows what `key` names, made from `shown`: its kept hierarchy, made
    /// again only when `shown` changed, or a new one. Only the shown
    /// hierarchy's action box is given this pass's closures.
    func show(_ key: AnyHashable?, _ shown: Shown, makeActions: () -> Actions, updateActions: (Actions) -> Void,
              root: (Actions) -> Root) {
        if var current, current.key == key {
            updateActions(current.actions)
            if current.shown != shown {
                current.host.rootView = root(current.actions)
                current.shown = shown
                self.current = current
            }
            return
        }
        // The keyboard stays in the panel: the editable text of what shows next takes it.
        let hadKeyboard = current.map { holdsKeyboard($0.host) } ?? false
        if let current {
            if let key = current.key {
                // Hidden, not taken out of the window: putting it back in the window would cost more than a frame.
                current.host.isHidden = true
                // A hidden panel keeps the size it had until it shows again.
                current.host.autoresizingMask = []
                keptHosts.insert(current, at: 0)
                ChatPanelKeeping.kept(key, by: self) { [weak self] in self?.letGo(key) }
            } else {
                current.host.removeFromSuperview()
            }
        }
        var next: Hosted
        let keptIndex = key.flatMap { key in keptHosts.firstIndex { $0.key == key } }
        if let index = keptIndex, let key {
            ChatPanelKeeping.taken(key, by: self)
            next = keptHosts.remove(at: index)
            updateActions(next.actions)
            if next.shown != shown {
                next.host.rootView = root(next.actions)
                next.shown = shown
                #if DEBUG
                DebugBenchmark.shared.panelMadeAgain()
                #endif
            }
            next.host.frame = bounds
            next.host.autoresizingMask = [.width, .height]
            next.host.isHidden = false
        } else {
            let actions = makeActions()
            updateActions(actions)
            let host = NSHostingView(rootView: root(actions))
            // The window's layout sizes the panel; its content never sizes the window's layout.
            host.sizingOptions = []
            // The window's layout has already placed the panel within the safe area.
            host.safeAreaRegions = []
            host.autoresizingMask = [.width, .height]
            host.frame = bounds
            addSubview(host)
            next = Hosted(key: key, host: host, actions: actions, shown: shown)
        }
        current = next
        if hadKeyboard { giveKeyboard(to: next.host) }
        #if DEBUG
        if keptIndex != nil, let key, next.host.window != nil { DebugBenchmark.shared.panelShownAgain(key) }
        #endif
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
}

/// A panel's hierarchy: the panel, with what the window's hierarchy gives
/// everything inside it set again here, since nothing crosses a hosting view
/// on its own. Values set inside the panel stay inside it.
struct ChatPanelRoot<Content: View>: View {
    let content: Content
    let theme: WovenTheme
    let model: ApplicationModel?
    let previewsDocuments: Bool
    let isEnabled: Bool
    let window: ChatPanelWindowActions

    var body: some View {
        content
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            // Command and an arrow key move between panels from inside one, as from the window.
            .onKeyPress(keys: ChatPanelDirection.arrowKeys, phases: .down, action: window.navigationKeyAction)
            .environment(\.openDocumentPreview, previewsDocuments ? window.forwardedOpenDocumentPreview : nil)
            .environment(\.openWorkspaceConversation, window.forwardedOpenWorkspaceConversation)
            .environment(\.workspaceApplicationModel, model)
            .environment(\.chatPanelWindowActions, window)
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
    let attachedNoteTitle: String?
    let draft: String
    let attachments: [AgentMessageAttachmentDraft]
    let sendInProgress: Bool
    let startsComposerCollapsed: Bool
    let showsClosePanel: Bool
    let showsAddPanel: Bool
    let focusRequestGeneration: Int?
    let isActivePanel: Bool
    /// The chat's native session is gone and a new one can take its place.
    let offersNewSession: Bool
}

/// A chat panel's actions, given the window's newest closures on every pass.
@MainActor final class ConversationPanelActions {
    var draft: Binding<String> = .constant("")
    /// One binding for the panel's life that reads and writes the newest `draft`.
    /// SwiftUI reads and writes a binding on the main thread.
    private(set) lazy var forwardedDraft = Binding<String>(
        get: { [unowned self] in MainActor.assumeIsolated { self.draft.wrappedValue } },
        set: { [unowned self] text in MainActor.assumeIsolated { self.draft.wrappedValue = text } })
    var activate: () -> Void = {}
    var close: () -> Void = {}
    var add: () -> Void = {}
    var send: () -> Void = {}
    var attachmentAction: (ComposerAttachmentAction) -> Void = { _ in }
    var removeAttachment: (String) -> Void = { _ in }
    var dropFiles: ([URL]) -> Bool = { _ in false }
    var commandNavigation: (ComposerNavigationDirection) -> Bool = { _ in false }
    var newSession: () -> Void = {}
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
