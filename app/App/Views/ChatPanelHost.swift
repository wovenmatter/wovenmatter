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

/// What a panel's hierarchy needs from the window's, through one box that each
/// pass of the window refreshes: the window's closures change on every pass,
/// and a panel must not be rebuilt for that.
@MainActor final class ChatPanelWindowActions {
    var captureDocumentPreview: CaptureDocumentPreview?
    var openImageViewer: (@MainActor (ImageViewerRequest) -> Void)?
    var openWorkspaceConversation: (String) -> Void = { _ in }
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
    /// `captureDocumentPreview`, for the panel's environment: one made on each
    /// pass would change the environment of everything in the panel.
    private(set) lazy var forwardedCaptureDocumentPreview: CaptureDocumentPreview = { [weak self] source in
        self?.captureDocumentPreview?(source) ?? { _, _ in }
    }
    /// One closure for the panel's life that calls the newest `openImageViewer`.
    private(set) lazy var forwardedOpenImageViewer: @MainActor (ImageViewerRequest) -> Void = { [weak self] request in
        self?.openImageViewer?(request)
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
    /// Something fills the panel's place: it waits, hidden, as it was.
    let isCovered: Bool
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
    @Environment(\.captureDocumentPreview) private var captureDocumentPreview
    @Environment(\.openImageViewer) private var openImageViewer
    @Environment(\.openWorkspaceConversation) private var openWorkspaceConversation
    @Environment(\.openURL) private var openURL
    @Environment(\.isEnabled) private var isEnabled

    /// What the panel is made from: a change in any of it makes the panel again.
    struct Shown: Equatable {
        let inputs: Inputs
        let theme: WovenTheme
        let previewsDocuments: Bool
        let showsImages: Bool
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
        window.captureDocumentPreview = captureDocumentPreview
        window.openImageViewer = openImageViewer
        window.openWorkspaceConversation = openWorkspaceConversation
        window.openURL = openURL
        window.navigate = navigate
        container.show(keptAs, shown, makeActions: makeActions,
                       updateActions: { updateActions($0, inputs) }) { actions, presence in
            root(inputs, actions, presence: presence, window: window)
        }
        container.cover(isCovered)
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
        Shown(inputs: inputs, theme: theme, previewsDocuments: captureDocumentPreview != nil,
              showsImages: openImageViewer != nil, isEnabled: isEnabled)
    }

    private func root(_ inputs: Inputs, _ actions: Actions, presence: ChatPanelPresence,
                      window: ChatPanelWindowActions) -> ChatPanelRoot<Content> {
        let shown = shown(inputs)
        return ChatPanelRoot(content: content(inputs, actions), theme: shown.theme, model: model,
                             previewsDocuments: shown.previewsDocuments, showsImages: shown.showsImages,
                             isEnabled: shown.isEnabled, window: window,
                             presence: presence)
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
    let showsImages: Bool
    let isEnabled: Bool
    let window: ChatPanelWindowActions
    let presence: ChatPanelPresence

    var body: some View {
        content
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            // Command and an arrow key move between panels from inside one, as from the window.
            .onKeyPress(keys: ChatPanelDirection.arrowKeys, phases: .down, action: window.navigationKeyAction)
            .environment(\.captureDocumentPreview, previewsDocuments ? window.forwardedCaptureDocumentPreview : nil)
            .environment(\.openImageViewer, showsImages ? window.forwardedOpenImageViewer : nil)
            .environment(\.openWorkspaceConversation, window.forwardedOpenWorkspaceConversation)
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
    let previewChatID: String?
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
    let pendingSend: PendingSend?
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

/// What a channel panel shows: a panel is made again only when this changes.
struct ChannelPanelInputs: Equatable {
    let panelID: ChatPanelID
    let target: ChannelTarget
    let isActive: Bool
    let context: WorkspaceVisibleContext?
    let headerInsets: ChannelHeaderInsets
    let focusGeneration: Int?
    let startsComposerCollapsed: Bool
    let showsClosePanel: Bool
    let showsAddPanel: Bool
}

/// A channel panel's actions, given the window's newest closures on every pass.
@MainActor final class ChannelPanelActions {
    var activate: () -> Void = {}
    var close: () -> Void = {}
    var add: () -> Void = {}
    var route: (ChannelTarget) -> Void = { _ in }
    var openSettings: () -> Void = {}
    var openConnections: () -> Void = {}
    var openProfiles: () -> Void = {}
}
