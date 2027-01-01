import AppKit
import SwiftUI
import UniformTypeIdentifiers
import WovenProtocol

private extension ChatPanelState {
    /// An agent opening a tab must not collapse a split chat layout.
    func showsAssets(_ tabs: WorkspaceAssetTabs) -> Bool {
        !hasAuxiliaryPanels && tabs.isPresented
    }
}

private extension ChatPanel {
    var assetOwner: ChatAssetStrips.Owner {
        if let target = channelTarget {
            return .chat(BrowserTab.channelOwner(target.channelID, thread: target.conversationID))
        }
        return conversationID.map(ChatAssetStrips.Owner.chat) ?? .draft
    }
}

final class ScrollHoverCoordinator: @unchecked Sendable {
    var isScrolling = false
    var hoveredToken: String?
    private var hoveredUpdate: ((Bool) -> Void)?

    func setScrolling(_ scrolling: Bool) {
        guard isScrolling != scrolling else { return }
        isScrolling = scrolling
        hoveredUpdate?(scrolling ? false : true)
    }

    func recordHover(_ hovering: Bool, token: String, update: @escaping (Bool) -> Void) {
        if hovering {
            // Entry can arrive before the previous row's exit. Clear it before
            // transferring ownership so its preview and pending delay end now.
            if hoveredToken != token {
                hoveredUpdate?(false)
            }
            hoveredToken = token
            hoveredUpdate = update
            if !isScrolling { update(true) }
        } else if hoveredToken == token {
            if !isScrolling { update(false) }
            hoveredToken = nil
            hoveredUpdate = nil
        }
    }

    func unregister(token: String) {
        guard hoveredToken == token else { return }
        hoveredToken = nil
        hoveredUpdate = nil
    }
}

struct ScrollHoverCoordinatorEnvironmentKey: EnvironmentKey {
    static let defaultValue = ScrollHoverCoordinator()
}

extension EnvironmentValues {
    var scrollHoverCoordinator: ScrollHoverCoordinator {
        get { self[ScrollHoverCoordinatorEnvironmentKey.self] }
        set { self[ScrollHoverCoordinatorEnvironmentKey.self] = newValue }
    }
}

/// What the window's hierarchy calls back into the window for, through the
/// environment and the scene's focused values. Each is one closure for the
/// window's life that calls the newest pass's: a closure made on every pass
/// is a new value each time, and every view below that reads the environment
/// would be drawn again on every pass of the window.
@MainActor final class WorkspaceWindowActions {
    private weak var previewAssets: WorkspaceAssetSession?
    private var activatePreviewPanel: @MainActor (ChatPanelID) -> Void = { _ in }
    typealias OpenPreview = @MainActor (URL, String?, WorkspaceAssetSession.Owner, DocumentPreviewSource) -> Void
    private var openDocumentPreview: OpenPreview = { _, _, _, _ in }
    private var openImageViewer: @MainActor (ImageViewerRequest) -> Void = { _ in }
    private var openConversation: @MainActor (String) -> Void = { _ in }
    private var openURL: @MainActor (URL) -> OpenURLAction.Result = { _ in .systemAction }
    private var menu: WorkspaceMenuActions?

    private lazy var forwardedCaptureDocumentPreview: CaptureDocumentPreview = { [weak self] source in
        guard let assets = self?.previewAssets else { return { _, _ in } }
        let owner: WorkspaceAssetSession.Owner
        switch source {
        case .workspace: owner = assets.owner
        case .chat(let panelID, let id):
            self?.activatePreviewPanel(panelID)
            owner = id.map(WorkspaceAssetSession.Owner.chat) ?? .draft
        case .channel(let panelID, _, let pane):
            self?.activatePreviewPanel(panelID)
            owner = .chat(BrowserTab.channelOwner(pane.channelID, thread: pane.conversationID))
        }
        let target = assets.assetTarget(for: owner)
        return { [weak self] url, identity in self?.openDocumentPreview(url, identity, target.owner, source) }
    }
    private lazy var forwardedOpenImageViewer: @MainActor (ImageViewerRequest) -> Void = { [weak self] request in
        self?.openImageViewer(request)
    }
    /// SwiftUI calls it on the main thread.
    private lazy var forwardedOpenConversation: (String) -> Void = { [weak self] id in
        MainActor.assumeIsolated { self?.openConversation(id) }
    }
    /// SwiftUI calls it on the main thread.
    private lazy var forwardedOpenURL = OpenURLAction { [weak self] url in
        MainActor.assumeIsolated { self?.openURL(url) ?? .systemAction }
    }
    private lazy var forwardedMenu = WorkspaceMenuActions(
        newChat: { [weak self] in self?.menu?.newChat() },
        newChannel: { [weak self] in self?.menu?.newChannel() },
        newNote: { [weak self] in self?.menu?.newNote() },
        newBrowserTab: { [weak self] in self?.menu?.newBrowserTab() },
        refresh: { [weak self] in self?.menu?.refresh() })

    func forwarding(assets: WorkspaceAssetSession, activate: @escaping @MainActor (ChatPanelID) -> Void,
                    openDocumentPreview open: @escaping OpenPreview) -> CaptureDocumentPreview {
        previewAssets = assets
        activatePreviewPanel = activate
        openDocumentPreview = open
        return forwardedCaptureDocumentPreview
    }

    func forwarding(openImageViewer open: @escaping @MainActor (ImageViewerRequest) -> Void) -> @MainActor (ImageViewerRequest) -> Void {
        openImageViewer = open
        return forwardedOpenImageViewer
    }

    func forwarding(openConversation open: @escaping @MainActor (String) -> Void) -> (String) -> Void {
        openConversation = open
        return forwardedOpenConversation
    }

    func forwarding(openURL open: @escaping @MainActor (URL) -> OpenURLAction.Result) -> OpenURLAction {
        openURL = open
        return forwardedOpenURL
    }

    func forwarding(_ menu: WorkspaceMenuActions) -> WorkspaceMenuActions {
        self.menu = menu
        return forwardedMenu
    }

    /// Lets go of the window's closures, which hold the view that holds this box.
    func forget() {
        previewAssets = nil
        activatePreviewPanel = { _ in }
        openDocumentPreview = { _, _, _, _ in }
        openImageViewer = { _ in }
        openConversation = { _ in }
        openURL = { _ in .systemAction }
        menu = nil
    }
}

struct WorkspaceView: View {
    @Bindable var model: ApplicationModel
    /// One for the window's life.
    @State private var windowActions = WorkspaceWindowActions()
    @State private var conversationToRename: WorkspaceConversationRecord?
    @State private var threadAction: ChannelThreadAction?
    /// A move waiting for the person's answer to the server's question.
    @State private var moveQuestion: ConversationMove?
    @State private var noteToRename: WorkspaceNoteRecord?
    @State private var showsWorkspaceTrash = false
    @State private var creatingChannel = false
    /// The pictures shown over the window, when any are.
    @State private var imageViewer: ImageViewerRequest?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @AppStorage(WovenTheme.storageKey) private var themeRawValue = WovenTheme.green.rawValue
    @AppStorage(SidebarStyle.storageKey) private var sidebarStyleRawValue = SidebarStyle.defaultStyle.rawValue
    @AppStorage("wovenmatter.layout.left-rail") private var leftRailRequested = true
    @AppStorage("wovenmatter.layout.right-rail") private var rightRailRequested = true
    @AppStorage("wovenmatter.layout.single-rail") private var singleRailRequested = true
    @AppStorage("wovenmatter.layout.chat-width-percent") private var chatWidthPercent = 58.0
    @AppStorage("wovenmatter.layout.note-on-left") private var noteOnLeft = false
    @State private var selectedAgentID: String?
    /// Chats being started, by the id their panel holds, with the agent and
    /// folder each is started with, so a new chat shows at once instead of
    /// after its start.
    @State private var startingChats: [String: StartingChat] = [:]
    @State private var chatPanels = ChatPanelState() {
        didSet {
            sidebarSelection.select(chatPanels.activeConversationID)
            // Like selection, change the strip synchronously: the next action
            // (opening a link, for example) already belongs to the new chat.
            let active = chatPanels.panel(id: chatPanels.activePanelID) ?? chatPanels.primary
            assets.owner = active.assetOwner
        }
    }
    /// The chat shown, for the sidebar's rows; set with the panels, in the same pass.
    @State private var sidebarSelection = SidebarSelection()
    /// The sidebar's actions, one set for the window's life.
    @State private var sidebarActions = SidebarActionsForwarder()
    /// The chat whose row is pressed: the active panel makes it ready, hidden,
    /// so letting go shows it as one shown before.
    @State private var preparedConversationID: String?
    private var assets: WorkspaceAssetSession { model.workspaceAssets }
    private var selectedNoteID: String? { assets.tabs.selectedNoteID }
    @State private var selectedProjectID: String?
    @State private var sidebarNavigation = SidebarNavigationState()
    @State private var destination = WindowDestination.workspace
    /// The one rail revealed while the window is too narrow for the requested rails.
    @State private var compactRail: SidebarSide?
    @State private var compactWorkspacePane = CompactWorkspacePane.chat
    @State private var noteFocusMode = false
    @State private var draftsByConversationID: [String: String] = [:]
    @State private var attachmentDraftsByConversation: [String: [AgentMessageAttachmentDraft]] = [:]
    /// Text cited from each chat's replies, waiting for its next message.
    @State private var citationsByConversation: [String: [ConversationCitation]] = [:]
    @State private var pendingSends: [String: PendingSend] = [:]
    @State private var showsAttachmentImporter = false
    @State private var archivedLibrarySource: WorkspaceLibraryItem?
    @State private var attachmentPicker: AttachmentPickerKind?
    @State private var attachmentTargetConversationID: String?
    @State private var notice: String?
    @State private var noticeTask: Task<Void, Never>?
    /// Each panel's new chat, shown while the panel has no chat. One no
    /// panel has changed yet is made as it is shown (`newChatDraft(in:)`).
    @State private var newChatDrafts: [ChatPanelID: NewChatDraft] = [:]
    @State private var newlyCreatedNoteID: String?

    private var theme: WovenTheme {
        WovenTheme(rawValue: themeRawValue) ?? .green
    }

    private var allAgents: [WorkspaceAgent] {
        model.workspace.agents
    }

    private var overview: WorkspaceOverview? {
        model.workspace.workspaceOverview
    }

    /// The chats the sidebar and chat lists show: each that has a message,
    /// and each another chat or a channel started, from the moment it exists.
    /// An open panel still finds its chat in `overview`.
    private var listedConversations: [WorkspaceConversationRecord] {
        overview?.listedConversations ?? []
    }

    /// The notes the sidebar lists.
    private var listedNotes: [WorkspaceNoteRecord] {
        (overview?.notes ?? []).filter { $0.kind == .note }
    }

    /// The apps the sidebar lists.
    private var listedApps: [WorkspaceNoteRecord] {
        (overview?.notes ?? []).filter { $0.kind == .html }
    }

    private var selectedConversationID: String? {
        chatPanels.activeConversationID
    }

    private var surfacePreferenceSignature: String {
        [
            themeRawValue,
            sidebarStyleRawValue,
            String(leftRailRequested),
            String(rightRailRequested),
            String(singleRailRequested),
            String(chatWidthPercent),
            String(noteOnLeft),
        ].joined(separator: "|")
    }

    private var sidebarStyle: SidebarStyle {
        SidebarStyle(rawValue: sidebarStyleRawValue) ?? .defaultStyle
    }

    var body: some View {
        workspaceWithAttachments
        .overlay {
            if let imageViewer {
                ImageViewerOverlay(request: imageViewer) { self.imageViewer = nil }
                    .id(imageViewer.id)
                    .environment(\.workspaceApplicationModel, model)
            }
        }
        .sidebarDragLayer()
        // Pictures in a chat open over the window, not in the side pane.
        .environment(\.openImageViewer, windowActions.forwarding(openImageViewer: { imageViewer = $0 }))
        .focusedSceneValue(\.workspaceMenuActions, windowActions.forwarding(WorkspaceMenuActions(
            newChat: createConversation,
            newChannel: { creatingChannel = true },
            newNote: { createNote() },
            newBrowserTab: openNewBrowserTab,
            refresh: { Task { await model.workspace.refresh() } }
        )))
        .environment(\.captureDocumentPreview, windowActions.forwarding(assets: assets, activate: activatePanel, openDocumentPreview: { url, identity, target, source in
            do {
                try assets.openDocument(url, identity: identity, for: target)
                // Like a link beside a thread, show the main chat only if that
                // same split is still active when the file arrives.
                if case .channel(let id, let panel, let pane) = source, panel != pane,
                   chatPanels.activePanelID == id, chatPanels.panel(id: id)?.channelTarget == panel {
                    chatPanels.setChannel(pane, in: id)
                }
                guard assets.owner == target else { return }
                destination = .workspace
                compactWorkspacePane = .note
                chatPanels.presentAsset()
            } catch {
                if assets.owner == target { showNotice(error.localizedDescription) }
            }
        }))
        .onChange(of: assets.notice) { _, message in
            if let message { showNotice(message); assets.notice = nil }
        }
        .onChange(of: model.channels.notice) { _, message in
            if let message { showNotice(message); model.channels.notice = nil }
        }
        .onChange(of: model.navigation.pendingDefaultAgentSettingsScope) { _, scope in
            if scope != nil { openUtility(.settings) }
        }
        .debugNavigation(openNote: selectNote, show: { destination = $0 })
        .debugRequest("trash") { showsWorkspaceTrash = true }
        // `browser` opens a new browser tab, as File > New Browser Tab does.
        .debugRequest("browser") { openNewBrowserTab() }
        // `chat:ID` opens a chat; `new:RUNTIME` starts one with this Mac's agent, `new:RUNTIME@MACHINE` there.
        .debugCommand("chat:") { selectConversation($0) }
        // The latest chats are read ahead, so choosing one shows it at once.
        .task(id: latestChatIDs) {
            for id in latestChatIDs { model.sessions.prefetch(id) }
        }
        // `bench:NAME|PATH|…` runs a chat benchmark (`DebugBenchmark`).
        .debugCommand("bench:") { request in
            #if DEBUG
            DebugBenchmark.shared.workspace = DebugBenchmark.Workspace(
                model: model, select: { selectConversation($0) }, prepare: { prepareConversation($0) },
                showPanels: { showBenchmarkPanels($0) }, pane: { showBenchmarkPane($0) })
            DebugBenchmark.shared.handle(request)
            #endif
        }
        // `source:CHAT` shows the oldest loaded Library item of CHAT in its chat, as the Library does.
        .debugCommand("source:") { conversationID in
            guard let item = model.library.items.last(where: { $0.conversationID == conversationID }) else { return }
            showInConversation(item)
        }
        .debugCommand("new:", startDebugChat)
        // `new-chat` does what New chat does.
        .debugRequest("new-chat") { createConversation() }
        // `new-channel` asks for a new channel, as File > New Channel does.
        .debugRequest("new-channel") { creatingChannel = true }
        // `channel:ID` opens a channel's chat; `channels-settings` Settings > Channels;
        // `channels` the channel list in the sidebar; `project:ID` a project (`project:` All projects).
        .debugCommand("channel:") { selectChannel(ChannelTarget(machineID: model.channels.machineID(of: $0) ?? "", channelID: $0)) }
        .debugRequest("channels-settings") { openChannelSettings() }
        .debugRequest("channels") { showPage(.channels) }
        .debugRequest("inbox") { showPage(.inbox) }
        .debugRequest("navigation") { showSidebarNavigation() }
        // The project with the most chats, and its newest chat.
        .debugRequest("project") {
            let chats = overview?.conversations ?? []
            guard let project = model.projects.max(by: { lhs, rhs in
                chats.filter { $0.folderID.map(lhs.folderIDs.contains) ?? false }.count
                    < chats.filter { $0.folderID.map(rhs.folderIDs.contains) ?? false }.count
            }) else { return }
            selectProject(project.id)
            if let chat = chats.first(where: { $0.folderID.map(project.folderIDs.contains) ?? false }) {
                selectConversation(chat.id)
            }
        }
        .debugCommand("project:") { selectProject($0.isEmpty ? nil : $0) }
        // `settings-page:NAME` opens a Settings page, as `--settings-page` does at launch.
        .debugCommand("settings-page:") { model.navigation.pendingConnectionsScope = $0 }
        .onChange(of: model.navigation.pendingConnectionsScope) { _, scope in
            if scope != nil { openUtility(.settings) }
        }
        .onReceive(NotificationCenter.default.publisher(for: MacAccessSetupModel.openSettingsNotification)) { _ in
            model.navigation.pendingConnectionsScope = "permissions"
            openUtility(.settings)
        }
        .onReceive(NotificationCenter.default.publisher(for: .init("wovenmatter.open-connections"))) { event in
            model.navigation.pendingConnectionsScope = event.object as? String ?? model.machines.thisMachine?.id
            openUtility(.settings)
        }
    }

    // Keep presentation and routing as separate opaque expressions so the
    // supported Xcode toolchains do not solve one enormous modifier chain.
    private var workspaceLayout: some View {
        GeometryReader { geometry in
            let layout = WorkspaceLayoutState.resolve(
                width: geometry.size.width,
                leftRailRequested: leftRailRequested,
                rightRailRequested: rightRailRequested,
                sidebarStyle: sidebarStyle,
                singleRailRequested: singleRailRequested,
                compactRail: compactRail
            )

            ZStack(alignment: .trailing) {
                desktopShell(layout: layout)
                .background(theme.palette.workspace)
                // Narrowing the window hides the rails again; widening restores
                // the rails the person requested.
                .onChange(of: layout.compact) { _, _ in compactRail = nil }
                .alert("Pi Durable switched models", isPresented: Binding(get: { model.sessions.defaultAgentFallbackNotice != nil }, set: { if !$0 { model.sessions.defaultAgentFallbackNotice = nil } })) {
                    Button("OK") { model.sessions.defaultAgentFallbackNotice = nil }
                } message: { Text(model.sessions.defaultAgentFallbackNotice ?? "") }
                .alert(moveQuestion?.question ?? "", isPresented: Binding(get: { moveQuestion != nil }, set: { if !$0 { moveQuestion = nil } }),
                       presenting: moveQuestion) { pending in
                    if pending.reason == .historyOnlyNeeded {
                        Button("Move Chat") { moveConversation(pending) }
                    } else if pending.reason == .cloneNeeded {
                        Button("Clone and Move") { moveConversation(pending.answering(clone: true)) }
                    } else {
                        Button("Move and Keep Going") { moveConversation(pending.answering(keepGoing: true)) }
                        Button("Move and Stop") { moveConversation(pending.answering(keepGoing: false)) }
                    }
                    Button("Cancel", role: .cancel) {}
                }
            }
        }
        .environment(\.wovenTheme, theme)
        .environment(\.workspaceApplicationModel, model)
        .environment(\.openURL, windowActions.forwarding(openURL: { openLink($0) }))
        .environment(\.openWorkspaceConversation, windowActions.forwarding(openConversation: { id in
            destination = .workspace
            // A channel chat that started a chat opens as the channel's chat.
            if let chat = model.channels.savedChats.first(where: { $0.session.id == id }) {
                selectChannel(channelTarget(chat.kind, channelID: chat.channelID, conversationID: chat.conversationID))
            } else {
                selectConversation(id)
            }
        }))
        .preferredColorScheme(theme.colorScheme)
        .tint(WovenPalette.primary)
        .foregroundStyle(WovenPalette.foreground)
    }

    private var workspaceConversationIDs: [String] {
        overview?.conversations.map(\.id) ?? []
    }

    private var workspaceNoteIDs: [String] {
        overview?.notes.map(\.id) ?? []
    }

    private func reconcileConversations(oldIDs: [String], ids: [String]) {
        let removed: Set<String> = Set(oldIDs).subtracting(ids)
        for panel in chatPanels.panels where panel.conversationID.map(removed.contains) == true {
            _ = chatPanels.setConversation(nil, in: panel.id)
        }
        selectDefaults()
    }

    private func reconcileNotes(oldIDs: [String], ids: [String]) {
        let removed: Set<String> = Set(oldIDs).subtracting(ids)
        for id in removed { assets.removeNote(id) }
    }

    private var workspaceNavigation: some View {
        workspaceLayout
        .onAppear {
            selectDefaults()
        }
        // The boxes hold the window's closures, and so this view, which holds them: let go when it leaves.
        .onDisappear {
            windowActions.forget()
            sidebarActions.forget()
        }
        .overlay(alignment: .top) { DictationFeedback().background(ConversationReaderCover()).padding(.top, 12) }
        .onChange(of: destination) { _, value in
            if value != .workspace { DictationModel.shared.leaveWorkspace() }
        }
        .onChange(of: allAgents.map(\.id)) { _, _ in selectDefaults() }
        .onChange(of: workspaceConversationIDs) { oldIDs, ids in
            reconcileConversations(oldIDs: oldIDs, ids: ids)
        }
        .onChange(of: workspaceNoteIDs) { oldIDs, ids in
            reconcileNotes(oldIDs: oldIDs, ids: ids)
        }
        .onChange(of: model.workspace.projectList) { old, list in
            followSelectedProject(from: old, to: list)
        }
        .onChange(of: selectedConversationID) { _, conversationID in
            if let conversationID {
                model.workspace.markConversationRead(id: conversationID)
            }
        }
        // A reply that arrives in the open chat is seen as it arrives.
        .onChange(of: selectedConversation?.unread) { _, unread in
            if unread == true, let conversationID = selectedConversationID {
                model.workspace.markConversationRead(id: conversationID)
            }
        }
        .onChange(of: chatPanels.activeChannelTarget) { _, target in
            if let target {
                model.channels.markRead(target)
            }
        }
        .onChange(of: chatPanels.activeChannelTarget.map { model.channels.isUnread($0) }) { _, unread in
            if unread == true, let target = chatPanels.activeChannelTarget {
                model.channels.markRead(target)
            }
        }
    }

    private var workspaceSurface: some View {
        workspaceNavigation
        .onChange(of: assets.paneIdentity) { _, _ in
            noteFocusMode = false
        }
        .onChange(of: chatPanels.showsAssets(assets.tabs)) { _, presented in
            if !presented {
                compactWorkspacePane = .chat
                noteFocusMode = false
                chatPanels.dismissAsset()
            } else {
                chatPanels.presentAsset()
                synchronizeSelectionToActivePanel()
            }
        }
        .onChange(of: sidebarStyleRawValue) { _, _ in
            compactRail = nil
        }
        .onChange(of: surfacePreferenceSignature) { _, _ in
            model.settings.persistMacSurfaceProfileFromUserDefaults()
        }
        .onDisappear { noticeTask?.cancel() }
        .sheet(isPresented: Binding(get: { assets.showsOutsideBrowser }, set: { assets.showsOutsideBrowser = $0 })) {
            OutsideBrowserPane(assets: assets, model: model)
        }
        .sheet(item: $conversationToRename) { conversation in
            RenameSheet(heading: "Rename chat", placeholder: "Chat name", initialTitle: conversation.title) { title in
                try await model.workspace.mutateConversation(id: conversation.id, mutation: .rename(title))
            }
        }
        .modifier(ChannelThreadPrompts(channels: model.channels, action: $threadAction, onError: showNotice))
        // A thread deleted here or on another machine: its panel goes back to the main chat.
        .onChange(of: chatPanels.panels.filter { $0.channelTarget.map(model.channels.isDeleted) == true }) { _, panels in
            for panel in panels {
                guard let target = panel.channelTarget else { continue }
                _ = chatPanels.setChannel(ChannelTarget(machineID: target.machineID, channelID: target.channelID), in: panel.id)
            }
        }
        .sheet(item: $noteToRename) { note in
            RenameSheet(heading: "Rename \(note.kind.displayName.lowercased())", placeholder: "\(note.kind.displayName) name", initialTitle: note.title) { title in
                try await model.workspace.mutateNote(id: note.id, mutation: .rename(title))
            }
        }
        .sheet(isPresented: $showsWorkspaceTrash) {
            WorkspaceTrashSheet(model: model)
        }
        .holdsHoverCards(while: creatingChannel)
        .sheet(isPresented: $creatingChannel) {
            NewChannelPrompt(channels: model.channels, onClose: { creatingChannel = false }, onCreate: selectChannel)
        }
        .sheet(item: $archivedLibrarySource) { item in
            LibrarySourceSheet(item: item, model: model)
        }
    }

    private var workspaceWithAttachments: some View {
        workspaceSurface
        .fileImporter(
            isPresented: $showsAttachmentImporter,
            allowedContentTypes: [.data],
            allowsMultipleSelection: true
        ) { result in
            switch result {
            case .success(let urls):
                if let conversationID = attachmentTargetConversationID {
                    _ = attachFiles(urls, conversationID: conversationID)
                }
                attachmentTargetConversationID = nil
            case .failure(let error):
                attachmentTargetConversationID = nil
                showNotice(error.localizedDescription)
            }
        }
        .sheet(item: $attachmentPicker) { kind in
            AttachmentPicker(
                kind: kind,
                notes: overview?.notes ?? [],
                conversations: listedConversations.filter {
                    $0.id != attachmentTargetConversationID
                },
                onSelectNote: { note in
                    if let conversationID = attachmentTargetConversationID {
                        appendAttachment(.reference(AgentMessageReferenceDraft(
                            kind: .note, resourceID: note.id, titleSnapshot: note.displayTitle)), conversationID: conversationID)
                    }
                    attachmentPicker = nil
                    attachmentTargetConversationID = nil
                },
                onSelectConversation: { conversation in
                    let targetConversationID = attachmentTargetConversationID
                    attachmentTargetConversationID = nil
                    attachmentPicker = nil
                    Task { @MainActor in
                        if let conversationID = targetConversationID {
                            appendAttachment(.reference(AgentMessageReferenceDraft(
                                kind: .conversation, resourceID: conversation.id, titleSnapshot: conversation.title)), conversationID: conversationID)
                        }
                    }
                }
            )
        }
    }

    private func desktopShell(layout: WorkspaceLayoutState) -> some View {
        let showLeftRailButton = !layout.showsLeftRail
        // Single and Adaptive have one sidebar, on the left.
        let showRightRailButton = sidebarStyle == .split && !layout.showsRightRail

        return HStack(spacing: WovenMetrics.shellGap) {
            if layout.showsLeftRail {
                railGroup(side: .left, collapsesAdaptivePages: layout.compact)
            }

            centerSurface(
                showLeftRailButton: showLeftRailButton,
                showRightRailButton: showRightRailButton,
                onLeftRail: { revealRail(side: .left, compact: layout.compact) },
                onRightRail: { revealRail(side: .right, compact: layout.compact) }
            )
            .frame(minWidth: WovenMetrics.workspaceMinimumWidth)

            if layout.showsRightRail {
                railGroup(side: .right, collapsesAdaptivePages: layout.compact)
            }
        }
        // A Page is a document like any other artifact, inside the same shell.
        .padding(.horizontal, WovenMetrics.shellInset)
        .padding(.bottom, WovenMetrics.shellInset)
        .animation(reduceMotion ? nil : .snappy(duration: 0.3), value: layout)
    }

    @ViewBuilder
    private func railGroup(
        side: SidebarSide,
        collapsesAdaptivePages: Bool
    ) -> some View {
        let pages = sidebarNavigation.pages(
            for: side,
            style: sidebarStyle,
            collapsesAdaptivePages: collapsesAdaptivePages
        )
        let usesUnifiedSurface = sidebarStyle == .adaptive && pages.count == 2

        let content = HStack(spacing: usesUnifiedSurface ? 0 : WovenMetrics.shellGap) {
            ForEach(pages, id: \.self) { page in
                rail(side: side, page: page, adaptiveExpanded: usesUnifiedSurface)
                    .frame(width: WovenMetrics.railWidth)
                    .background {
                        if !usesUnifiedSurface {
                            RailBackground()
                        }
                }
            }
        }

        if usesUnifiedSurface {
            content
                .background {
                    RailBackground()
                }
                .overlay {
                    Rectangle()
                        .fill(theme.palette.border)
                        .frame(width: 0.5)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
                .clipShape(DesktopShapes.windowAlignedSurface)
        } else {
            content
        }
    }

    private func rail(
        side: SidebarSide,
        page: SidebarPage,
        adaptiveExpanded: Bool
    ) -> some View {
        return SidebarRail(
            model: model,
            side: side,
            page: page,
            style: sidebarStyle,
            adaptiveExpanded: adaptiveExpanded,
            agents: allAgents,
            machines: model.projectDevices,
            projects: model.projects,
            conversations: listedConversations,
            notes: listedNotes,
            apps: listedApps,
            runningConversationIDs: model.workspace.runningConversationIDs,
            selectedProjectID: selectedProjectID,
            selection: sidebarSelection,
            selectedNoteID: selectedNoteID,
            channels: model.channels,
            selectedChannelTarget: chatPanels.activeChannelTarget,
            workspaceContent: sidebarNavigation.content,
            shownPage: sidebarNavigation.shownContent(style: sidebarStyle),
            destination: destination,
            actions: sidebarActions.forwarding(SidebarActions(
                onCollapse: collapseRail,
                onShowNavigation: showSidebarNavigation,
                onUtility: openUtility,
                onNewBrowserTab: openExpandedBrowserTab,
                onOpenUpdates: { model.navigation.pendingConnectionsScope = "updates" },
                onSelectProject: selectProject,
                onSelectConversation: selectConversation,
                onPrepareConversation: prepareConversation,
                onSelectNote: selectNote,
                onCreateAgent: {
                    openUtility(.settings)
                },
                onCreateNote: { createNote(projectID: $0) },
                onCreateApp: { createNote(kind: .html, projectID: $0) },
                onCreateProject: createProject,
                onLinkDevice: linkDevice,
                onUnlinkDevice: unlinkDevice,
                onSetDefaultDevice: setDefaultDevice,
                onRenameProject: renameProject,
                onSetProjectPinned: setProjectPinned,
                onMoveProject: moveProject,
                onDeleteProject: deleteProject,
                onSetFolderReferencePaths: setFolderReferencePaths,
                onCreateChatInProject: createChatInProject,
                onShowTrash: { showsWorkspaceTrash = true },
                onConversationAction: handleConversationAction,
                onNoteAction: handleNoteAction,
                onUnavailableMutation: showUnavailableMutation,
                onShowPage: showPage,
                onSelectChannel: selectChannel,
                onThreadAction: { threadAction = $0 },
                onOpenChannelSettings: openChannelSettings
            ))
        )
        // Choosing another chat changes only the two rows that show it.
        .equatable()
    }

    private func collapseRail(side: SidebarSide) {
        if compactRail == side {
            compactRail = nil
        } else if sidebarStyle != .split {
            singleRailRequested = false
        } else if side == .left {
            leftRailRequested = false
        } else {
            rightRailRequested = false
        }
    }

    private func revealRail(side: SidebarSide, compact: Bool) {
        if compact {
            // A compact window has room for one rail beside the conversation.
            singleRailRequested = true
            compactRail = side
        } else if sidebarStyle != .split {
            singleRailRequested = true
        } else if side == .left {
            leftRailRequested = true
        } else {
            rightRailRequested = true
        }
    }

    private func showSidebarNavigation() {
        sidebarNavigation.showNavigation()
        destination = .workspace
    }

    private func centerSurface(
        showLeftRailButton: Bool,
        showRightRailButton: Bool,
        onLeftRail: @escaping () -> Void,
        onRightRail: @escaping () -> Void
    ) -> some View {
        let presentsAssets = destination == .workspace && chatPanels.showsAssets(assets.tabs)
        return ZStack(alignment: .top) {
            Group {
                switch destination {
                case .workspace:
                    WorkspaceSurface(
                        model: model,
                        agents: allAgents,
                        conversations: overview?.conversations ?? [],
                        chatPanels: chatPanels,
                        assets: assets,
                        draftsByConversationID: $draftsByConversationID,
                        attachmentDraftsByConversation: attachmentDraftsByConversation,
                        citationsByConversation: citationsByConversation,
                        pendingSends: pendingSends,
                        compactPane: $compactWorkspacePane,
                        noteFocusMode: $noteFocusMode,
                        chatWidthPercent: $chatWidthPercent,
                        noteOnLeft: $noteOnLeft,
                        reservesLeadingRailControlSpace: showLeftRailButton,
                        reservesTrailingRailControlSpace: showRightRailButton,
                        newlyCreatedNoteID: newlyCreatedNoteID,
                        onNewNoteFocusHandled: { noteID in
                            if newlyCreatedNoteID == noteID {
                                newlyCreatedNoteID = nil
                            }
                        },
                        onActivatePanel: activatePanel,
                        onAddPanel: addPanel,
                        onClosePanel: closePanel,
                        onNavigatePanel: navigatePanel,
                        onSend: send,
                        onAttachmentAction: handleAttachmentAction,
                        onRemoveAttachment: removeAttachment,
                        onCite: cite,
                        onChangeCitation: changeCitation,
                        onDropFiles: attachFiles,
                        startingChats: $startingChats,
                        preparedConversationID: preparedConversationID,
                        newChat: newChatPresentation(in:),
                        onChannelRoute: { target, panelID in
                            _ = chatPanels.setChannel(target, in: panelID)
                        },
                        onOpenLink: { url, panelID, shownChat, channel in openLink(url, from: panelID, in: shownChat, channel: channel) },
                        onOpenChannelSettings: openChannelSettings
                    )
                case .scheduledTasks:
                    ScheduledTasksSurface(
                        model: model,
                        onOpenSession: { conversationID in
                            destination = .workspace
                            selectConversation(conversationID)
                        }
                    )
                case .library:
                    LibrarySurface(
                        library: model.library, vault: model.vault, assets: assets,
                        reservesLeadingRailControlSpace: showLeftRailButton,
                        reservesTrailingRailControlSpace: showRightRailButton,
                        onShowInConversation: showInConversation
                    ) { prompt, attachment in
                        let key = NewChatDraft.draftKey(chatPanels.activePanelID)
                        if let attachment { appendAttachment(attachment, conversationID: key) }
                        let existing = draftsByConversationID[key] ?? ""
                        draftsByConversationID[key] = existing.isEmpty ? prompt : existing + "\n\n" + prompt
                        openNewChat(folderID: nil)
                    }
                case .usage:
                    UsageView(
                        model: model,
                        reservesRailControlSpace: showLeftRailButton || showRightRailButton
                    )
                case .settings:
                    SettingsView(
                        model: model,
                        reservesRailControlSpace: showLeftRailButton || showRightRailButton
                    )
                }
            }

            HStack {
                if showLeftRailButton {
                    RevealRailButton(side: .left,
                        width: presentsAssets ? WovenMetrics.assetToolbarControlWidth : WovenMetrics.floatingControlSize,
                        height: presentsAssets ? WovenMetrics.assetToolbarControlHeight : WovenMetrics.floatingControlSize,
                        action: onLeftRail)
                }
                Spacer()
                if destination == .workspace && !chatPanels.showsAssets(assets.tabs) {
                    Button {
                        let opened: Bool
                        if let existing = assets.tabs.selected ?? assets.tabs.tabs.first {
                            assets.select(existing)
                            opened = true
                        } else {
                            opened = assets.openBrowser() != nil
                        }
                        if opened {
                            chatPanels.presentAsset()
                            compactWorkspacePane = .note
                        }
                    } label: {
                        // As tall as the rail buttons, so it stays centred on a channel's header row with or without them.
                        Image(systemName: "rectangle.on.rectangle").font(.system(size: 16))
                            .frame(width: 32, height: WovenMetrics.floatingControlSize)
                    }
                    .buttonStyle(WovenIconButtonStyle())
                    .contextMenu {
                        if !assets.outsideTabs.tabs.isEmpty {
                            Button("Outside agents’ browser") { assets.showsOutsideBrowser = true }
                        }
                        if !assets.unassigned.isEmpty {
                            Menu("Close a previous tab") {
                                ForEach(assets.unassigned, id: \.self) { id in
                                    Button(assets.title(for: .browser(id), notes: [])) { assets.close(.browser(id)) }
                                }
                            }
                        }
                        if assets.owner.sessionID != nil, !assets.unassigned.isEmpty {
                            Section("Move a previous tab to this chat") {
                                ForEach(assets.unassigned, id: \.self) { id in
                                    Button(assets.title(for: .browser(id), notes: [])) {
                                        Task {
                                            await assets.bringHere(id)
                                            if assets.tabs.selected == .browser(id) { chatPanels.presentAsset() }
                                        }
                                    }
                                }
                            }
                        }
                    }
                    .help(assets.tabs.tabs.isEmpty ? "Open browser" : "Show tabs")
                    .accessibilityLabel(assets.tabs.tabs.isEmpty ? "Open browser" : "Show tabs")
                }
                if showRightRailButton {
                    RevealRailButton(side: .right,
                        width: presentsAssets ? WovenMetrics.assetToolbarControlWidth : WovenMetrics.floatingControlSize,
                        height: presentsAssets ? WovenMetrics.assetToolbarControlHeight : WovenMetrics.floatingControlSize,
                        action: onRightRail)
                }
            }
            .padding(.leading, WovenMetrics.floatingControlInset)
            // The rightmost button is centred in the chat's right margin, over
            // the panel button beside the composer.
            .padding(.trailing, presentsAssets ? WovenMetrics.floatingControlInset
                : (ConversationMetrics.sideInset - (showRightRailButton ? WovenMetrics.floatingControlSize : 32)) / 2)
            .padding(.vertical, presentsAssets ? WovenMetrics.assetToolbarVerticalPadding : WovenMetrics.floatingControlInset)

            if let notice {
                Text(notice)
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(WovenPalette.foreground)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 9)
                    .background(theme.palette.surface.opacity(0.94))
                    .clipShape(Capsule())
                    .overlay { Capsule().stroke(theme.palette.border, lineWidth: 1) }
                    .shadow(color: WovenPalette.foreground.opacity(0.08), radius: 16, y: 8)
                    .padding(.top, 14)
                    .transition(.move(edge: .top).combined(with: .opacity))
            }
        }
        .background(theme.palette.workspace)
        .clipped()
    }

    private var selectedConversation: WorkspaceConversationRecord? {
        overview?.conversations.first { $0.id == selectedConversationID }
    }

    private func selectDefaults() {
        // A channel's main chat is a complete selection; there is no chat to restore.
        if chatPanels.activeChannelTarget != nil { return }
        // A successful creation may arrive before the read projection. Keep its
        // selected ID until the next snapshot instead of restoring an older chat.
        if selectedConversationID != nil && selectedConversation == nil { return }
        if let selectedConversation {
            selectedAgentID = model.workspace.agent(id: selectedConversation.agentID)?.id
            return
        }
        // A panel without a chat shows its new chat.
    }

    /// Opens the chat or channel chat a Library item was sent in, at
    /// its message; a chat no longer in the sidebar shows the message alone.
    private func showInConversation(_ item: WorkspaceLibraryItem) {
        if let chat = item.item.channel {
            let target = channelTarget(chat.kind, channelID: chat.channelID, conversationID: chat.conversationID)
            model.channels.pendingMessage = ChannelMessageTarget(channelID: target.channelID, conversationID: chat.conversationID,
                                                         entry: chat.entry, sequence: item.item.sequence)
            selectChannel(target)
        } else if overview?.conversations.contains(where: { $0.id == item.conversationID }) == true {
            model.navigation.libraryMessageTarget = item
            destination = .workspace
            selectConversation(item.conversationID)
        } else {
            archivedLibrarySource = item
        }
    }

    /// Where a channel chat opens, on the machine that runs the channel.
    private func channelTarget(_ kind: SavedChannelChat.Kind, channelID: String, conversationID: Int) -> ChannelTarget {
        let host = model.channels.machineID(of: channelID) ?? ""
        switch kind {
        case .main: return ChannelTarget(machineID: host, channelID: channelID)
        case .thread: return ChannelTarget(machineID: host, channelID: channelID, conversationID: conversationID)
        }
    }

    private func selectChannel(_ target: ChannelTarget) {
        _ = chatPanels.replaceActiveChannel(with: target)
        selectedAgentID = nil
        destination = .workspace
        compactWorkspacePane = .chat
    }

    private func openChannelSettings() {
        model.navigation.pendingChannelsSettings = true
        openUtility(.settings)
    }

    /// `shownChat` is the chat the link is in, while one chosen after it still loads.
    /// `channel` is the main chat or thread it is in, which a panel can show side by side.
    private func openLink(_ url: URL, from panelID: ChatPanelID? = nil, in shownChat: String? = nil,
                          channel: ChannelTarget? = nil) -> OpenURLAction.Result {
        var panel = panelID.flatMap { chatPanels.panel(id: $0) }
        if let shownChat, panel?.conversationID != nil { panel?.conversationID = shownChat }
        if let channel, panel?.channelTarget?.channelID == channel.channelID { panel?.channelTarget = channel }
        if let page = WovenAppLink(url) {
            guard let target = panel?.channelTarget else { return .discarded }
            switch page {
            case .accounts:
                // Channels use the sign-ins of the machine they run on.
                model.navigation.pendingConnectionsScope = model.channels.machineID(of: target.channelID) ?? target.machineID
            case .channelProfiles:
                model.navigation.pendingChannelProfiles = true
                openChannelSettings()
            }
            return .handled
        }

        // A chat's or channel's link opens on the machine it runs on, so its
        // localhost is that machine's own, which only the in-app browser reaches.
        let machine = panel.flatMap { $0.machineID(ofChannel: model.channels.machineID(of:), ofChat: chatMachine) }
        let elsewhere = machine.flatMap { model.machines.machine(id: $0) }?.isThisMachine == false
            && url.host.map(isLoopbackHost) == true
        guard WebLinkDestination.accepts(url), WebLinkDestination.current == .inAppBrowser || elsewhere,
              assets.openBrowser(url: url.absoluteString, fallback: elsewhere ? nil : url,
                                 machine: machine, for: panel?.assetOwner) != nil else {
            // This Mac's default browser would reach this Mac's localhost instead.
            return elsewhere ? .handled : .systemAction
        }
        // A link in the main chat beside a thread shows the main chat, whose tab it is.
        if let panel, let target = panel.channelTarget, chatPanels.panel(id: panel.id)?.channelTarget != target {
            _ = chatPanels.setChannel(target, in: panel.id)
        }
        // The browser sits beside one panel: the one the link came from.
        chatPanels.presentAsset(beside: panel?.id)
        destination = .workspace
        compactWorkspacePane = .note
        return .handled
    }

    /// The machine a chat runs on.
    private func chatMachine(_ id: String) -> String? {
        overview?.conversations.first { $0.id == id }?.machineID
    }

    private func selectProject(_ id: String?) {
        selectedProjectID = id
        showPage(.project)
    }

    /// A selected project that joined another follows its folders there; one removed is
    /// let go. One not listed yet, just made on another device, stays selected.
    private func followSelectedProject(from old: [ProjectRecord], to list: [ProjectRecord]) {
        guard let id = selectedProjectID, !list.contains(where: { $0.id == id }),
              let previous = old.first(where: { $0.id == id }) else { return }
        selectedProjectID = list.first { !previous.folderIDs.isDisjoint(with: $0.folderIDs) }?.id
    }

    /// Opens the Inbox, the channels, notes or apps where a project's chats open.
    private func showPage(_ content: SidebarWorkspaceContent) {
        sidebarNavigation.show(content)
        showWorkspacePage()
    }

    private func showWorkspacePage() {
        destination = .workspace
        // Only one rail fits a compact window; show the content-rail page.
        if sidebarStyle == .split, compactRail == .left {
            compactRail = .right
        }
    }

    /// The chats with the latest activity, which are read ahead.
    private var latestChatIDs: [String] {
        let chats = model.workspace.workspaceOverview?.conversations.filter { !$0.isArchived } ?? []
        return chats.sorted { ($0.lastMessageAt ?? .distantPast) > ($1.lastMessageAt ?? .distantPast) }
            .prefix(Self.latestChatsReadAhead).map(\.id)
    }
    private static let latestChatsReadAhead = 8

    private func selectConversation(_ id: String) {
        if preparedConversationID != nil { preparedConversationID = nil }
        guard let conversation = overview?.conversations.first(where: { $0.id == id }) else { return }
        model.sessions.followAhead(id)
        _ = chatPanels.replaceActiveConversation(with: id)
        selectedAgentID = model.workspace.agent(id: conversation.agentID)?.id
        destination = .workspace
        compactWorkspacePane = .chat
    }

    /// A chat's row is pressed: its newest page is read, and the active panel
    /// makes the chat ready while the row is held. Choosing it on letting go
    /// then shows it at once; a press let go elsewhere leaves it kept, as a
    /// chat shown before is. Nil: the row is let go, and nothing more is made ready.
    private func prepareConversation(_ id: String?) {
        guard let id else {
            if preparedConversationID != nil { preparedConversationID = nil }
            return
        }
        model.sessions.prefetch(id)
        guard destination == .workspace, chatPanels.activeConversationID != id,
              preparedConversationID != id else { return }
        preparedConversationID = id
    }

    #if DEBUG
    /// One panel per chat, the first in the primary panel (`bench:scroll`).
    private func showBenchmarkPanels(_ chats: [String]) {
        var state = ChatPanelState(primaryConversationID: chats.first)
        var added: [ChatPanelID] = []
        for chat in chats.dropFirst() {
            let id = ChatPanelID(rawValue: UUID().uuidString.lowercased())
            guard let from = ([ChatPanelID.primary] + added).first(where: { state.canAddPanel(from: $0) }),
                  state.addPanel(from: from, newPanelID: id, conversationID: chat) else { break }
            added.append(id)
        }
        state.activatePanel(.primary)
        chatPanels = state
        destination = .workspace
        compactWorkspacePane = .chat
    }

    /// `bench:panes`. Nothing answers at the link, so nothing leaves this Mac.
    private func showBenchmarkPane(_ step: DebugBenchmark.PaneStep) -> Bool {
        switch step {
        case .hide: assets.tabs.hide()
        case .link(let chat):
            guard let panel = chatPanels.panels.first(where: { $0.conversationID == chat }) else { return false }
            _ = openLink(URL(string: "http://127.0.0.1:9/")!, from: panel.id)
        case .expand(let fills): noteFocusMode = fills
        case .closeTab:
            let tab = assets.tabs.selected
            assets.tabs.hide()
            if let tab { assets.close(tab) }
        }
        return assets.tabs.isPresented
    }
    #endif

    private func selectNote(_ id: String) {
        showNote(id, for: assets.owner)
    }

    private func showNote(_ id: String, for target: ChatAssetStrips.Owner) {
        assets.openNote(id, for: target)
        guard assets.owner == target, assets.tabs.selectedNoteID == id else { return }
        chatPanels.presentAsset()
        destination = .workspace
        compactWorkspacePane = .note
    }

    /// A new note or app, in a project or in none.
    private func createNote(kind: NoteArtifactKind = .note, projectID: String? = nil) {
        guard assets.tabs.noteIDs.count < WorkspaceAssetTabs.maximumNotes else {
            showNotice(WorkspaceAssetTabs.Capacity.notes.localizedDescription)
            return
        }
        model.workspace.clearNoteMutationError()
        let target = assets.assetTarget
        Task {
            guard let noteID = await model.workspace.createNote(
                projectID: projectID,
                kind: kind
            ) else {
                showNotice(model.workspace.noteMutationError ?? "The note could not be created.")
                return
            }
            if assets.owner == target.owner { newlyCreatedNoteID = noteID }
            showNote(noteID, for: target.owner)
        }
    }

    private func createProject(name: String, machineID: String, externalRoot: URL?) {
        model.workspace.clearProjectMutationError()
        Task {
            guard let folder = await model.workspace.createFolder(name: name, machineID: machineID, externalRoot: externalRoot) else {
                showNotice(model.workspace.projectMutationError ?? "The project could not be created.")
                return
            }
            selectProject(folder.projectID)
        }
    }

    private func renameProject(id: String, name: String) {
        updateProject(id, name: name, failure: "The project could not be renamed.")
    }

    private var selectedProject: ProjectRecord? {
        model.workspace.project(id: selectedProjectID)
    }

    /// Links a folder on `machineID` to the project: a new directory, or an existing one.
    /// A directory already in another project brings that project in with every device
    /// it has. A device already linked keeps its earlier folder's chats in the project,
    /// and its new chats use this one.
    private func linkDevice(_ project: ProjectRecord, machineID: String, name: String, externalRoot: URL?) {
        model.workspace.clearProjectMutationError()
        Task {
            guard await model.workspace.createFolder(name: name, machineID: machineID, externalRoot: externalRoot,
                                                     projectID: project.id) != nil else {
                showNotice(model.workspace.projectMutationError ?? "The folder could not be linked.")
                return
            }
        }
    }

    private func unlinkDevice(_ project: ProjectRecord, machineID: String) {
        model.workspace.clearProjectMutationError()
        Task {
            guard await model.workspace.unlinkDevice(machineID, from: project.id) else {
                showNotice(model.workspace.projectMutationError ?? "The device could not be unlinked.")
                return
            }
        }
    }

    private func setDefaultDevice(_ project: ProjectRecord, machineID: String) {
        updateProject(project.id, defaultMachineID: machineID, failure: "The default device could not be saved.")
    }

    private func setProjectPinned(id: String, isPinned: Bool) {
        updateProject(id, isPinned: isPinned, failure: "The project could not be updated.")
    }

    private func updateProject(_ id: String, name: String? = nil, isPinned: Bool? = nil, defaultMachineID: String? = nil,
                                 failure: String) {
        model.workspace.clearProjectMutationError()
        Task {
            guard await model.workspace.updateProject(id: id, name: name, isPinned: isPinned,
                                                        defaultMachineID: defaultMachineID) else {
                showNotice(model.workspace.projectMutationError ?? failure)
                return
            }
        }
    }

    /// Moves the project among the pinned or other projects.
    private func moveProject(id: String, move: ProjectMove) {
        model.workspace.clearProjectMutationError()
        let ordered = ProjectRecord.split(model.projects)
        guard let project = model.workspace.project(id: id) else { return }
        var group = project.isPinned ? ordered.pinned : ordered.unpinned
        let ids = group.map(\.id)
        guard let index = ids.firstIndex(of: id) else { return }
        let order: [String]? = switch move {
        case .up: index > 0 ? ids.moving(id, to: ids[index - 1], .before) : nil
        case .down: index < ids.count - 1 ? ids.moving(id, to: ids[index + 1], .after) : nil
        case .before(let target): ids.moving(id, to: target, .before)
        case .after(let target): ids.moving(id, to: target, .after)
        }
        guard let order else { return }
        group = order.compactMap { id in group.first { $0.id == id } }
        let shown = project.isPinned ? group + ordered.unpinned : ordered.pinned + group
        // Shown in its new place at once; the save follows.
        model.workspace.showProjectOrder(shown.map(\.id))
        Task {
            guard await model.workspace.setProjectOrder(shown) else {
                showNotice(model.workspace.projectMutationError ?? "The project could not be moved.")
                return
            }
        }
    }

    /// Removes the project from every device; `deleteDirectories` also deletes the
    /// directories Woven made for it.
    private func deleteProject(id: String, deleteDirectories: Bool) {
        model.workspace.clearProjectMutationError()
        Task {
            guard await model.workspace.deleteProject(id: id, deleteDirectories: deleteDirectories) else {
                showNotice(model.workspace.projectMutationError ?? "The project could not be removed.")
                return
            }
            if selectedProjectID == id { selectProject(nil) }
        }
    }

    private func setFolderReferencePaths(id: String, paths: [String]) {
        model.workspace.clearProjectMutationError()
        Task {
            guard await model.workspace.setFolderReferencePaths(id: id, paths: paths) else {
                showNotice(model.workspace.projectMutationError ?? "The reference locations could not be updated.")
                return
            }
        }
    }

    /// A new chat in a project or in none. The sidebar stays where it is.
    private func createChatInProject(_ id: String?) {
        openNewChat(folderID: model.workspace.project(id: id)?.preferredFolder?.id)
    }

    private func handleConversationAction(_ conversation: WorkspaceConversationRecord, action: ConversationMenuAction) {
        if case .rename = action {
            conversationToRename = conversation
            return
        }
        if case .movePin(let neighborID) = action {
            model.workspace.moveConversationPin(id: conversation.id, to: neighborID)
            return
        }
        Task {
            do {
                switch action {
                case .rename: break
                case .setPinned(let pinned):
                    try await model.workspace.mutateConversation(id: conversation.id, mutation: .setPinned(pinned))
                case .movePin: break
                case .moveToTrash:
                    try await model.workspace.mutateConversation(id: conversation.id, mutation: .moveToTrash)
                    for panel in chatPanels.panels where panel.conversationID == conversation.id {
                        _ = chatPanels.setConversation(nil, in: panel.id)
                    }
                    selectDefaults()
                    showNotice("Chat moved to Trash.")
                case .export(let format):
                    let url = try await model.workspace.exportConversation(id: conversation.id, format: format)
                    if try await ConversationExport.save(url: url, title: conversation.title, format: format) {
                        showNotice("Chat exported.")
                    }
                case .move(let machineID, let folderID):
                    moveConversation(ConversationMove(conversationID: conversation.id, machineID: machineID, folderID: folderID))
                }
            } catch {
                showNotice(error.localizedDescription)
            }
        }
    }

    /// Moves a chat, asking the person when its server asks: whether to clone the chat's
    /// repository there, or whether its working agent keeps going after a move to another
    /// project.
    private func moveConversation(_ move: ConversationMove) {
        Task {
            do {
                let moved = try await model.workspace.moveConversation(
                    id: move.conversationID, to: move.machineID, folderID: move.folderID, clone: move.clone,
                    keepGoing: move.keepGoing, historyOnly: move.reason == .historyOnlyNeeded)
                model.sessions.conversationState(for: move.conversationID)?.moved(to: moved.machineID)
            } catch let error as ProtocolError where [.cloneNeeded, .keepGoingNeeded, .historyOnlyNeeded].contains(error.code) {
                moveQuestion = move.asking(error.message, reason: error.code)
            } catch {
                showNotice(error.localizedDescription)
            }
        }
    }

    private func handleNoteAction(_ note: WorkspaceNoteRecord, action: NoteMenuAction) {
        if case .rename = action {
            noteToRename = note
            return
        }
        if case .movePin(let neighborID) = action {
            model.workspace.moveNotePin(id: note.id, to: neighborID)
            return
        }
        // Shown in its new project at once; the save follows.
        if case .moveToProject(let projectID) = action { model.workspace.showNote(id: note.id, inProject: projectID) }
        Task {
            do {
                switch action {
                case .rename: break
                case .setPinned(let pinned):
                    try await model.workspace.mutateNote(id: note.id, mutation: .setPinned(pinned))
                case .movePin: break
                case .moveToProject(let projectID):
                    try await model.workspace.mutateNote(id: note.id, mutation: .moveToProject(projectID))
                case .moveToTrash:
                    try await model.workspace.mutateNote(id: note.id, mutation: .moveToTrash)
                    assets.removeNote(note.id)
                    showNotice("Note moved to Trash.")
                case .export(let format):
                    let export = try await model.workspace.exportNote(id: note.id, format: format)
                    if try await NoteExport.save(export) {
                        showNotice("Note exported.")
                    }
                }
            } catch {
                showNotice(error.localizedDescription)
            }
        }
    }

    private func openNewBrowserTab() {
        openNewBrowserTab(expanded: false)
    }

    /// The sidebar's browser button: a new tab with the browser filling the window.
    private func openExpandedBrowserTab() {
        openNewBrowserTab(expanded: true)
    }

    private func openNewBrowserTab(expanded: Bool) {
        guard assets.openBrowser() != nil else { return }
        destination = .workspace
        compactWorkspacePane = .note
        if expanded { noteFocusMode = true }
        chatPanels.presentAsset()
    }

    /// New chat: the active panel shows its new chat, in the project the
    /// sidebar shows.
    private func createConversation() {
        openNewChat(folderID: selectedProject?.preferredFolder?.id)
    }

    /// Shows the active panel's new chat, moved to `folderID` (on its
    /// machine), else to this Mac without a folder. Its text stays.
    private func openNewChat(folderID: String?) {
        let panelID = chatPanels.activePanelID
        _ = chatPanels.setConversation(nil, in: panelID)
        updateNewChat(in: panelID) { $0.move(to: model.workspace.folder(id: folderID), thisMachineID: thisMachineID, harness: harness) }
        selectedAgentID = nil
        destination = .workspace
        compactWorkspacePane = .chat
        chatPanels.focusComposer(in: panelID)
    }

    private var thisMachineID: String { model.machines.thisMachine?.id ?? "" }

    /// The harness for a new chat on `machineID`: `preferred` when it is
    /// ready there, else the one last started there or anywhere, else the first ready.
    private func harness(on machineID: String, preferred: RuntimeKind? = nil) -> RuntimeKind {
        if model.workspace.isRemoteDevice(machineID) { return .piDurable }
        return NewChatHarnessMemory.pick(among: model.workspace.agents(on: machineID), preferred: preferred,
                                  lastHere: NewChatHarnessMemory.last(on: machineID),
                                  lastAnywhere: NewChatHarnessMemory.last(on: nil))
    }

    /// A panel's new chat: the one it has, else one in the project the sidebar shows.
    /// One whose folder was removed moves to no project.
    private func newChatDraft(in panelID: ChatPanelID) -> NewChatDraft {
        guard var draft = newChatDrafts[panelID] else {
            return NewChatDraft(folder: selectedProject?.preferredFolder,
                                thisMachineID: thisMachineID, harness: { harness(on: $0) })
        }
        if model.workspace.workspaceOverview != nil, draft.folderID != nil, model.workspace.folder(id: draft.folderID) == nil {
            draft.move(to: nil, thisMachineID: thisMachineID, harness: { harness(on: $0, preferred: $1) })
        }
        return draft
    }

    private func updateNewChat(in panelID: ChatPanelID, _ change: (inout NewChatDraft) -> Void) {
        var draft = newChatDraft(in: panelID)
        change(&draft)
        newChatDrafts[panelID] = draft
    }

    /// What a panel's new chat shows, and what changing it does.
    private func newChatPresentation(in panelID: ChatPanelID) -> NewChatPresentation {
        let draft = newChatDraft(in: panelID)
        let runtimeKind = AgentRuntimeKind(runtime: draft.runtime)
        let defaultTools = model.agentTools.defaults(runtime: draft.runtime, machineID: draft.machineID).enabled
        return NewChatPresentation(
            draft: draft,
            runtimeKind: runtimeKind,
            harnessName: runtimeKind?.displayName ?? draft.runtime.rawValue,
            settings: model.settings.newSessionSettings(runtime: draft.runtime, machineID: draft.machineID, chosen: draft.chosen),
            harnesses: ComposerHarness.list(model.workspace.agents(on: draft.machineID), current: draft.runtime),
            projectID: model.workspace.folder(id: draft.folderID)?.projectID,
            projectName: model.projectName(ofFolder: draft.folderID),
            projectChoices: model.projects.map { ComposerProject(id: $0.id, name: $0.name) },
            deviceName: model.projectDevice(draft.machineID)?.name,
            devices: newChatDevices(draft),
            worktree: newChatWorktree(draft),
            tools: NewChatTools(enabled: draft.tools ?? defaultTools) { group, enabled in
                updateNewChat(in: panelID) { draft in
                    var groups = draft.tools ?? defaultTools
                    if enabled { groups.insert(group) } else { groups.remove(group) }
                    draft.tools = groups
                }
            },
            onSelectProject: { projectID in
                updateNewChat(in: panelID) {
                    $0.move(to: model.workspace.project(id: projectID)?.preferredFolder, thisMachineID: thisMachineID,
                            harness: harness)
                }
            },
            onSelectDevice: { machineID in
                updateNewChat(in: panelID) { draft in
                    let folder = model.workspace.project(containing: draft.folderID)?.current(on: machineID)
                    draft.move(to: folder, on: machineID, harness: harness)
                }
            },
            onSelectWorktree: { worktree in updateNewChat(in: panelID) { $0.worktree = worktree } },
            onSelectHarness: { choice in
                switch choice.state {
                case .available: updateNewChat(in: panelID) { $0.choose(choice.runtimeKind.runtime) }
                case .unavailable: openHarnessSettings(choice.runtimeKind, on: draft.machineID)
                case .selected: break
                }
            },
            onChange: { change in updateNewChat(in: panelID) { $0.chosen.merge(change) } }
        )
    }

    /// Whether a new chat starts in a new worktree, as chosen in it, else as
    /// its project's setting says; nil while its folder is not known to be in
    /// a git repository.
    private func newChatWorktree(_ draft: NewChatDraft) -> Bool? {
        guard let folderID = draft.folderID, model.workspace.folderRepositories[folderID] == true else { return nil }
        return prefersWorktree(draft)
    }

    private func prefersWorktree(_ draft: NewChatDraft) -> Bool {
        guard !model.workspace.isRemoteDevice(draft.machineID), let folderID = draft.folderID else { return false }
        return draft.worktree ?? model.settings.newChatWorktree(projectID: model.workspace.folder(id: folderID)?.projectID)
    }

    /// The devices a new chat can run on: its project's (every device's in All
    /// projects), each available while it is online.
    private func newChatDevices(_ draft: NewChatDraft) -> [ComposerDevice] {
        let ids = model.workspace.project(containing: draft.folderID)?.machineIDs ?? model.projectDevices.map(\.id)
        return ids.compactMap { id in
            model.projectDevice(id).map {
                ComposerDevice(id: id, name: $0.name, available: $0.isOnline)
            }
        }
    }

    /// Opens a harness's page in Settings, for the machine a new chat is on.
    private func openHarnessSettings(_ runtimeKind: AgentRuntimeKind, on machineID: String) {
        model.navigation.pendingConnectionsScope = SettingsHarnessScope(runtimeKind: runtimeKind, machineID: machineID).scope
    }

    /// Take the draft out of the editor immediately. The person can type
    /// their next message while the owner prepares the first one.
    private func beginSend(_ key: String, session: SessionStore? = nil) -> PendingSend? {
        guard pendingSends[key] == nil else { return nil }
        let pending = PendingSend(
            text: draftsByConversationID[key] ?? "",
            attachments: attachmentDraftsByConversation[key] ?? [],
            citations: citationsByConversation[key] ?? [],
            previousMessageID: session?.lastPersonalMessageID,
            steering: session?.isRunning == true)
        pendingSends[key] = pending
        draftsByConversationID[key] = nil
        attachmentDraftsByConversation[key] = nil
        citationsByConversation[key] = nil
        return pending
    }

    private func restore(_ pending: PendingSend, to key: String) {
        draftsByConversationID[key] = [pending.text, draftsByConversationID[key] ?? ""]
            .filter { !$0.isEmpty }.joined(separator: "\n\n")
        attachmentDraftsByConversation[key, default: []].insert(contentsOf: pending.attachments, at: 0)
        citationsByConversation[key, default: []].insert(contentsOf: pending.citations, at: 0)
    }

    /// Starts a panel's new chat with its first message, then shows it there.
    /// One that cannot start keeps its text and attachments.
    private func sendNewChat(from panelID: ChatPanelID) {
        let key = NewChatDraft.draftKey(panelID)
        guard let pending = beginSend(key) else { return }
        let draft = newChatDraft(in: panelID)
        let capturedWorkspace = panelID == .primary && !chatPanels.hasAuxiliaryPanels && assets.owner == .draft
            ? assets.snapshot(notes: overview?.notes ?? [], title: \.title)
            : nil
        Task { @MainActor in
            do {
                // Sent before its folder was known to be in a git repository.
                if prefersWorktree(draft), let folderID = draft.folderID, model.workspace.folderRepositories[folderID] == nil {
                    await model.workspace.loadFolderRepository(folderID, machineID: draft.machineID)
                }
                let worktree = newChatWorktree(draft) == true
                if worktree { pendingSends[key]?.worktree = true }
                let conversationID = try await model.workspace.startChat(draft, worktree: worktree, input: AgentMessageInput(
                    text: pending.message, attachments: pending.attachments, visibleWorkspace: capturedWorkspace))
                if !model.workspace.isRemoteDevice(draft.machineID) { NewChatHarnessMemory.remember(draft.runtime, on: draft.machineID) }
                if panelID == .primary {
                    assets.startChat(conversationID, isActive: chatPanels.activePanelID == panelID)
                }
                // Keep whatever was typed during setup with the chat it was for.
                draftsByConversationID[conversationID] = draftsByConversationID.removeValue(forKey: key)
                attachmentDraftsByConversation[conversationID] = attachmentDraftsByConversation.removeValue(forKey: key)
                // The next new chat starts from what this one started with.
                newChatDrafts[panelID] = nil
                if chatPanels.panel(id: panelID)?.conversationID == nil, chatPanels.panel(id: panelID)?.channelTarget == nil {
                    // It shows at once, as the new chat it is, until its first view arrives.
                    let agent = model.workspace.agents.first {
                        $0.machineID == draft.machineID && $0.runtimeKind.runtime == draft.runtime
                    }
                    startingChats[conversationID] = StartingChat(agent: agent, folderID: draft.folderID, pending: pending)
                    _ = chatPanels.setConversation(conversationID, in: panelID)
                    if chatPanels.activePanelID == panelID { synchronizeSelectionToActivePanel() }
                }
            } catch {
                restore(pending, to: key)
                showNotice("The message was not sent: \(error.localizedDescription) Your draft is preserved.")
            }
            pendingSends[key] = nil
        }
    }

    /// `RUNTIME` opens a new chat with that runtime on this Mac, `RUNTIME@MACHINE`
    /// on that machine, with any runtime its server offers (a dev instance's
    /// stand-in, say); its first Send starts it as any new chat's does.
    private func startDebugChat(_ runtime: String) {
        let parts = runtime.split(separator: "@", maxSplits: 1).map(String.init)
        let machineID = parts.count == 2 ? parts[1] : thisMachineID
        openNewChat(folderID: nil)
        updateNewChat(in: chatPanels.activePanelID) { draft in
            draft.move(to: nil, thisMachineID: machineID) { _, preferred in preferred }
            draft.choose(RuntimeKind(rawValue: parts[0]))
        }
    }

    private func openUtility(_ next: WindowDestination) {
        destination = next
    }

    private func showUnavailableMutation(_ label: String) {
        showNotice("\(label) is not available yet.")
    }

    private func showNotice(_ message: String) {
        noticeTask?.cancel()
        notice = message
        noticeTask = Task {
            try? await Task.sleep(for: .seconds(3))
            guard !Task.isCancelled else { return }
            withAnimation(.easeOut(duration: 0.2)) { notice = nil }
        }
    }

    private func activatePanel(_ panelID: ChatPanelID) {
        guard chatPanels.activePanelID != panelID else { return }
        guard chatPanels.activatePanel(panelID) else { return }
        synchronizeSelectionToActivePanel()
    }

    private func addPanel(from panelID: ChatPanelID) {
        let newPanelID = ChatPanelID(rawValue: UUID().uuidString.lowercased())
        let openConversationIDs = Set(chatPanels.panels.compactMap(\.conversationID))
        let conversationID = ConversationSelection
            .mostRecentAvailableConversationID(
                in: listedConversations,
                excluding: openConversationIDs
            )
        guard chatPanels.addPanel(
            from: panelID,
            newPanelID: newPanelID,
            conversationID: conversationID
        ) else { return }
        compactWorkspacePane = .chat
        noteFocusMode = false
        synchronizeSelectionToActivePanel()
    }

    private func closePanel(_ panelID: ChatPanelID) {
        guard chatPanels.closePanel(panelID) else { return }
        synchronizeSelectionToActivePanel()
    }

    private func navigatePanel(_ direction: ChatPanelDirection) -> Bool {
        guard chatPanels.navigate(direction) != nil else { return false }
        synchronizeSelectionToActivePanel()
        return true
    }

    private func synchronizeSelectionToActivePanel() {
        guard let conversation = selectedConversation else { return }
        selectedAgentID = model.workspace.agent(id: conversation.agentID)?.id
        model.workspace.markConversationRead(id: conversation.id)
    }

    /// Sends the draft of the chat a panel shows, to that chat. While a
    /// chosen chat loads, the one still on screen is the one its composer shows.
    private func send(from panelID: ChatPanelID, shownConversationID: String?) {
        if let selectedConversation = overview?.conversations.first(where: { $0.id == shownConversationID }) {
            let conversationID = selectedConversation.id
            let session = model.sessions.session(for: conversationID)
            guard let pending = beginSend(conversationID, session: session) else { return }
            let capturedWorkspace = panelID == .primary && !chatPanels.hasAuxiliaryPanels && assets.owner == .chat(conversationID)
                ? assets.snapshot(notes: overview?.notes ?? [], title: \.title)
                : nil
            Task { @MainActor in
                defer { pendingSends[conversationID] = nil }
                do {
                    try await session.send(AgentMessageInput(
                        text: pending.message, attachments: pending.attachments, visibleWorkspace: capturedWorkspace))
                    session.acceptedSend = pending.shouldShow(in: session) ? pending : nil
                } catch {
                    restore(pending, to: conversationID)
                    if chatPanels.activeConversationID == conversationID {
                        showNotice("\(error.localizedDescription) Your draft is preserved.")
                    }
                }
            }
            return
        } else if chatPanels.panel(id: panelID)?.channelTarget == nil {
            sendNewChat(from: panelID)
        }
    }

    private func handleAttachmentAction(
        from panelID: ChatPanelID,
        _ action: ComposerAttachmentAction
    ) {
        activatePanel(panelID)
        attachmentTargetConversationID = draftKey(in: panelID)
        switch action {
        case .upload: showsAttachmentImporter = true
        case .note: attachmentPicker = .note
        case .conversation: attachmentPicker = .conversation
        }
    }

    @discardableResult
    private func attachFiles(
        _ urls: [URL],
        to panelID: ChatPanelID
    ) -> Bool {
        attachFiles(urls, conversationID: draftKey(in: panelID))
    }

    /// Where a panel's text and attachments are kept: under its chat, else its new chat.
    private func draftKey(in panelID: ChatPanelID) -> String {
        chatPanels.panel(id: panelID)?.conversationID ?? NewChatDraft.draftKey(panelID)
    }

    @discardableResult
    private func attachFiles(_ urls: [URL], conversationID: String) -> Bool {
        Task { @MainActor in
            let scoped = urls.filter { $0.startAccessingSecurityScopedResource() }
            defer {
                scoped.forEach { $0.stopAccessingSecurityScopedResource() }
                ComposerPasteboardAttachments.releaseTemporaryAttachments(urls)
            }
            do {
                for attachment in try await model.sessions.stageMessageAttachments(urls) {
                    appendAttachment(attachment, conversationID: conversationID)
                }
            } catch {
                showNotice(error.localizedDescription)
            }
        }
        return true
    }

    private func appendAttachment(
        _ attachment: AgentMessageAttachmentDraft,
        conversationID: String
    ) {
        do {
            try attachmentDraftsByConversation[conversationID, default: []].attach(attachment)
        } catch {
            showNotice(error.localizedDescription)
        }
    }

    /// Adds text cited from a reply to the panel's next message, and puts
    /// the typing focus in its composer for anything to say with it.
    private func cite(_ citation: ConversationCitation, from panelID: ChatPanelID) {
        activatePanel(panelID)
        citationsByConversation[draftKey(in: panelID), default: []].append(citation)
        chatPanels.focusComposer(in: panelID)
    }

    /// Puts an edited citation in the place of the one with its id, or with none removes it.
    private func changeCitation(_ id: String, to edited: ConversationCitation?, in panelID: ChatPanelID) {
        let key = draftKey(in: panelID)
        guard let index = citationsByConversation[key]?.firstIndex(where: { $0.id == id }) else { return }
        if let edited {
            citationsByConversation[key]?[index] = edited
        } else {
            citationsByConversation[key]?.remove(at: index)
        }
    }

    private func removeAttachment(
        _ id: String,
        from panelID: ChatPanelID
    ) {
        attachmentDraftsByConversation[draftKey(in: panelID), default: []]
            .removeAll { $0.id == id }
    }

    private func conversation(
        in panelID: ChatPanelID
    ) -> WorkspaceConversationRecord? {
        guard let conversationID = chatPanels.panel(id: panelID)?.conversationID else {
            return nil
        }
        return overview?.conversations.first { $0.id == conversationID }
    }

}

/// A chat being started: the agent it is started with and the folder it is started in.
struct StartingChat {
    let agent: WorkspaceAgent?
    let folderID: String?
    let pending: PendingSend
}

enum WindowDestination: String, Equatable {
    case workspace
    case scheduledTasks
    case library
    case usage
    case settings
}

/// The chat each panel showed last, read while a panel is drawn to keep its
/// chat on screen until the one chosen has loaded.
final class ShownConversations {
    /// By the view that shows the panel (`ChatPanel.viewID`): it keeps its chat as the panel becomes the primary one.
    var ids: [ChatPanelID: String?] = [:]
}

struct WorkspaceSurface: View {
    @Bindable var model: ApplicationModel
    let agents: [WorkspaceAgent]
    let conversations: [WorkspaceConversationRecord]
    let chatPanels: ChatPanelState
    @Bindable var assets: WorkspaceAssetSession
    @Binding var draftsByConversationID: [String: String]
    let attachmentDraftsByConversation: [String: [AgentMessageAttachmentDraft]]
    let citationsByConversation: [String: [ConversationCitation]]
    let pendingSends: [String: PendingSend]
    @Binding var compactPane: CompactWorkspacePane
    @Binding var noteFocusMode: Bool
    @Binding var chatWidthPercent: Double
    @Binding var noteOnLeft: Bool
    let reservesLeadingRailControlSpace: Bool
    let reservesTrailingRailControlSpace: Bool
    let newlyCreatedNoteID: String?
    let onNewNoteFocusHandled: (String) -> Void
    let onActivatePanel: (ChatPanelID) -> Void
    let onAddPanel: (ChatPanelID) -> Void
    let onClosePanel: (ChatPanelID) -> Void
    let onNavigatePanel: (ChatPanelDirection) -> Bool
    /// Sends from a panel, naming the chat it shows.
    let onSend: (ChatPanelID, String?) -> Void
    let onAttachmentAction: (ChatPanelID, ComposerAttachmentAction) -> Void
    let onRemoveAttachment: (String, ChatPanelID) -> Void
    let onCite: (ConversationCitation, ChatPanelID) -> Void
    let onChangeCitation: (String, ConversationCitation?, ChatPanelID) -> Void
    let onDropFiles: ([URL], ChatPanelID) -> Bool
    /// Chats being started, with their agents and folders, until their first view arrives.
    @Binding var startingChats: [String: StartingChat]
    /// The chat whose row is pressed, which the active panel makes ready.
    let preparedConversationID: String?
    /// A panel's new chat, shown while it has no chat.
    let newChat: (ChatPanelID) -> NewChatPresentation
    let onChannelRoute: (ChannelTarget, ChatPanelID) -> Void
    let onOpenLink: (URL, ChatPanelID, String?, ChannelTarget?) -> OpenURLAction.Result
    /// One for the surface's life.
    @State private var linkActions = ChatPanelLinkActions()
    @State private var channelLinkActions = ChannelLinkActions()
    let onOpenChannelSettings: () -> Void
    /// The chat each panel shows now, nil for none (see `conversation(for:)`).
    /// The chat each panel showed last. Not observed: recording what was just
    /// drawn draws nothing again.
    @State private var shownConversationIDs = ShownConversations()
    /// Command and an arrow key between the panels, one action for the surface's life.
    @State private var panelKeys = ChatPanelWindowActions()

    var body: some View {
        GeometryReader { geometry in
            let presented = chatPanels.showsAssets(assets.tabs)
            let splitCompact = geometry.size.width < WovenMetrics.splitBreakpoint
            // The asset pane fills the surface: the chat waits under it, hidden.
            let covered = presented && (splitCompact ? compactPane == .note : noteFocusMode)
            let split = presented && !splitCompact && !noteFocusMode
            // The chats have one place in the hierarchy however the asset
            // pane shows: a chat made again would open at its latest reply.
            HStack(spacing: 0) {
                if split, noteOnLeft {
                    assetPane()
                        .frame(minWidth: WovenMetrics.assetPaneMinimumWidth)
                    splitSeparator(totalWidth: geometry.size.width)
                }
                ChatPanelGrid(state: chatPanels, primaryOnly: presented) { panelID in
                    chatPanel(panelID, showNoteButton: presented && splitCompact, isCovered: covered)
                }
                .frame(width: presented && !splitCompact ? chatWidth(for: geometry.size.width) : nil)
                if split, !noteOnLeft {
                    splitSeparator(totalWidth: geometry.size.width)
                    assetPane()
                        .frame(minWidth: WovenMetrics.assetPaneMinimumWidth)
                }
            }
            .coordinateSpace(name: "workspace-split")
            .frame(width: geometry.size.width, height: geometry.size.height)
            .overlay {
                if covered { assetPane(compact: splitCompact) }
            }
        }
        .onKeyPress(keys: ChatPanelDirection.arrowKeys, phases: .down,
                    action: panelKeys.navigationKeyAction(navigating: navigatePanels))
        // The boxes hold this surface's navigation and links, and so the surface, which holds them: let go when it leaves.
        .onDisappear {
            panelKeys.navigate = { _ in false }
            linkActions.forget()
            channelLinkActions.forget()
        }
    }

    private func assetPane(compact: Bool = false) -> some View {
        AssetPane(
            model: model, assets: assets, compact: compact, noteOnLeft: $noteOnLeft,
            focused: $noteFocusMode,
            reservesLeadingRailControlSpace: reservesLeadingRailControlSpace,
            reservesTrailingRailControlSpace: reservesTrailingRailControlSpace,
            newlyCreatedNoteID: newlyCreatedNoteID, onNewNoteFocusHandled: onNewNoteFocusHandled,
            onBack: { compactPane = .chat }
        ).id(assets.paneIdentity)
    }

    private func splitSeparator(totalWidth: CGFloat) -> some View {
        SplitSeparator(
            totalWidth: totalWidth,
            noteOnLeft: noteOnLeft,
            chatWidthPercent: $chatWidthPercent
        )
    }

    /// The open artifacts and browser tabs a message sent from the panel now
    /// shares: a chat's composer says so, and a channel's also sends them.
    private func sharedWorkspace(for panelID: ChatPanelID) -> WorkspaceVisibleContext? {
        guard panelID == .primary, !chatPanels.hasAuxiliaryPanels, assets.owner == chatPanels.primary.assetOwner else { return nil }
        _ = assets.pageRevision
        return assets.snapshot(notes: model.workspace.workspaceOverview?.notes ?? [], title: \.title)
    }

    private func chatPanel(
        _ panelID: ChatPanelID,
        showNoteButton: Bool,
        isCovered: Bool
    ) -> some View {
        Group {
            if let target = chatPanels.panel(id: panelID)?.channelTarget {
                channelPanel(panelID, target: target, showNoteButton: showNoteButton, isCovered: isCovered)
            } else {
                conversationPanel(panelID, showNoteButton: showNoteButton, isCovered: isCovered)
            }
        }
        .environment(\.openURL, linkActions.action(for: panelID) { onOpenLink($0, panelID, shownConversationID(in: panelID), nil) })
    }

    /// The reveal-rail and assets buttons float over the panels at the window's top edges.
    private func channelHeaderInsets(for panelID: ChatPanelID, showNoteButton: Bool) -> ChannelHeaderInsets {
        // In compact mode the chat spans both edges, with the Tabs pill on the right.
        if showNoteButton {
            return ChannelHeaderInsets(left: reservesLeadingRailControlSpace ? 44 : 0, right: 128)
        }
        let reachesLeadingEdge = panelID == .primary && !(chatPanels.showsAssets(assets.tabs) && noteOnLeft)
        let reachesTrailingEdge = panelID == .primary ? !chatPanels.hasAuxiliaryPanels && !(chatPanels.showsAssets(assets.tabs) && !noteOnLeft) : true
        return ChannelHeaderInsets(
            left: reachesLeadingEdge && reservesLeadingRailControlSpace ? 44 : 0,
            right: !reachesTrailingEdge ? 0 : (reservesTrailingRailControlSpace ? 88 : 44)
        )
    }

    private func channelPanel(
        _ panelID: ChatPanelID,
        target: ChannelTarget,
        showNoteButton: Bool,
        isCovered: Bool
    ) -> some View {
        let inputs = ChannelPanelInputs(
            panelID: panelID,
            target: target,
            isActive: chatPanels.activePanelID == panelID,
            context: sharedWorkspace(for: panelID),
            headerInsets: channelHeaderInsets(for: panelID, showNoteButton: showNoteButton),
            focusGeneration: chatPanels.focusRequest?.panelID == panelID ? chatPanels.focusRequest?.generation : nil,
            startsComposerCollapsed: panelID != .primary,
            showsClosePanel: chatPanels.canClosePanel(panelID),
            showsAddPanel: chatPanels.canAddPanel(from: panelID)
        )
        let channels = model.channels
        let links = channelLinkActions
        links.update(panelID) { onOpenLink($0, panelID, nil, $1) }
        return ZStack(alignment: .topTrailing) {
            ChatPanelHost(inputs: inputs, isCovered: isCovered, makeActions: ChannelPanelActions.init, updateActions: { actions, _ in
                actions.activate = { onActivatePanel(panelID) }
                actions.close = { onClosePanel(panelID) }
                actions.add = { onAddPanel(panelID) }
                actions.route = { onChannelRoute($0, panelID) }
                actions.openSettings = onOpenChannelSettings
                actions.openConnections = {
                    // Channels use the sign-ins of the machine they run on.
                    model.navigation.pendingConnectionsScope = model.channels.machineID(of: target.channelID) ?? target.machineID
                }
                actions.openProfiles = {
                    model.navigation.pendingChannelProfiles = true
                    onOpenChannelSettings()
                }
            }, navigate: navigatePanels) { inputs, actions in
                ChannelConversationSurface(
                    channels: channels,
                    panelID: inputs.panelID,
                    target: inputs.target,
                    isActive: inputs.isActive,
                    context: inputs.context,
                    headerInsets: inputs.headerInsets,
                    focusGeneration: inputs.focusGeneration,
                    startsComposerCollapsed: inputs.startsComposerCollapsed,
                    showsClosePanel: inputs.showsClosePanel,
                    showsAddPanel: inputs.showsAddPanel,
                    linkActions: links,
                    onActivate: { actions.activate() },
                    onClosePanel: { actions.close() },
                    onAddPanel: { actions.add() },
                    onRoute: { actions.route($0) },
                    onOpenSettings: { actions.openSettings() },
                    onOpenConnections: { actions.openConnections() },
                    onOpenProfiles: { actions.openProfiles() }
                )
            }
            if showNoteButton, !isCovered { compactAssetsButton }
        }
    }

    private var compactAssetsButton: some View {
        Button {
            compactPane = .note
        } label: {
            Label("Tabs", systemImage: "rectangle.on.rectangle")
                .font(.system(size: 12, weight: .medium))
                .padding(.horizontal, 10)
                .frame(height: 32)
        }
        .buttonStyle(PillButtonStyle())
        .padding(.trailing, 52)
        .padding(.top, 12)
    }

    private func conversationPanel(
        _ panelID: ChatPanelID,
        showNoteButton: Bool,
        isCovered: Bool
    ) -> some View {
        let chosenID = chatPanels.panel(id: panelID)?.conversationID
        let starting = chosenID.flatMap { startingChats[$0] }
        // A chat being started shows at once, as the new chat it is.
        let conversation = starting == nil
            ? conversation(for: panelID)
            : conversations.first { $0.id == chosenID }
        let inputs = panelInputs(panelID, conversation: conversation, starting: starting,
                                 focusRequestGeneration: chatPanels.focusRequest?.panelID == panelID
                                     ? chatPanels.focusRequest?.generation
                                     : nil)
        // The chat whose row is pressed, as this panel will show it, made
        // ready hidden; its composer asks for the keyboard once it shows.
        let prepared = preparedConversationID.flatMap { id -> (key: AnyHashable, inputs: ConversationPanelInputs)? in
            guard chatPanels.activePanelID == panelID, id != conversation?.id,
                  let record = conversations.first(where: { $0.id == id }) else { return nil }
            return (id, panelInputs(panelID, conversation: record, starting: nil, focusRequestGeneration: nil))
        }
        let model = self.model
        return ZStack(alignment: .topTrailing) {
            // Each chat's hierarchy is kept a while, so going back to it shows it at once.
            ChatPanelHost(inputs: inputs, isCovered: isCovered, keptAs: conversation?.id, prepared: prepared,
                          makeActions: ConversationPanelActions.init,
                          updateActions: { actions, inputs in
                // The chat the hierarchy shows, not the one chosen while it
                // loads, nor the one shown while it is made ready.
                let shownChat = inputs.conversation
                actions.draft = draftBinding(for: shownChat?.id ?? NewChatDraft.draftKey(panelID))
                actions.activate = { onActivatePanel(panelID) }
                actions.close = { onClosePanel(panelID) }
                actions.add = { onAddPanel(panelID) }
                actions.send = { onSend(panelID, shownChat?.id) }
                actions.attachmentAction = { onAttachmentAction(panelID, $0) }
                actions.removeAttachment = { onRemoveAttachment($0, panelID) }
                actions.cite = { onCite($0, panelID) }
                actions.changeCitation = { onChangeCitation($0, $1, panelID) }
                actions.dropFiles = { onDropFiles($0, panelID) }
                actions.commandNavigation = handleComposerNavigation
            }, navigate: navigatePanels) { inputs, actions in
                CloudConversation(
                    model: model,
                    agent: inputs.agent,
                    conversation: inputs.conversation,
                    startingAgent: inputs.startingAgent,
                    startingFolderID: inputs.startingFolderID,
                    newChat: inputs.newChat,
                    attachedNoteTitle: inputs.attachedNoteTitle,
                    draft: ConversationDraft(text: inputs.draft, binding: actions.forwardedDraft),
                    attachments: inputs.attachments,
                    citations: inputs.citations,
                    pendingSend: inputs.pendingSend,
                    startsComposerCollapsed: inputs.startsComposerCollapsed,
                    showsClosePanel: inputs.showsClosePanel,
                    showsAddPanel: inputs.showsAddPanel,
                    focusRequestGeneration: inputs.focusRequestGeneration,
                    isActivePanel: inputs.isActivePanel,
                    onActivatePanel: { actions.activate() },
                    onClosePanel: { actions.close() },
                    onAddPanel: { actions.add() },
                    onSend: { actions.send() },
                    onAttachmentAction: { actions.attachmentAction($0) },
                    onRemoveAttachment: { actions.removeAttachment($0) },
                    onCite: { actions.cite($0) },
                    onChangeCitation: { actions.changeCitation($0, $1) },
                    onDropFiles: { actions.dropFiles($0) },
                    onCommandNavigation: { actions.commandNavigation($0) }
                )
                .environment(\.documentPreviewSource, .chat(inputs.panelID, inputs.previewChatID))
            }
            if showNoteButton, !isCovered { compactAssetsButton }
        }
        .task(id: conversation?.id) {
            guard let conversation else { return }
            // The open chat follows its live state until it closes.
            await model.sessions.follow(conversation.id)
        }
        .task(id: chatPanels.panel(id: panelID)?.conversationID) {
            // The chosen chat loads while the one on screen stays.
            guard let chosen = chatPanels.panel(id: panelID)?.conversationID else { return }
            await model.sessions.follow(chosen)
        }
        .onChange(of: conversation?.id, initial: true) { _, shown in
            if let viewID = chatPanels.panel(id: panelID)?.viewID { shownConversationIDs.ids[viewID] = .some(shown) }
        }
        .onChange(of: starting != nil && conversation?.id == chosenID
                  && conversation.flatMap { model.sessions.conversationState(for: $0.id)?.hasLoaded } == true, initial: true) { _, started in
            if started, let chosenID { startingChats[chosenID] = nil }
        }
    }

    /// What a panel showing `conversation` is made from.
    private func panelInputs(_ panelID: ChatPanelID, conversation: WorkspaceConversationRecord?,
                             starting: StartingChat?, focusRequestGeneration: Int?) -> ConversationPanelInputs {
        let draftKey = conversation?.id ?? NewChatDraft.draftKey(panelID)
        // `/goal` only sets the chat's goal: no message goes, and nothing is shared.
        let setsGoal = AgentMessageInput(
            text: ConversationCitation.message(draftsByConversationID[draftKey, default: ""], citing: citationsByConversation[draftKey] ?? []),
            attachments: attachmentDraftsByConversation[draftKey] ?? []).goal != nil
        return ConversationPanelInputs(
            previewChatID: conversation?.id ?? chatPanels.panel(id: panelID)?.conversationID,
            panelID: panelID,
            agent: agent(for: conversation) ?? starting?.agent,
            conversation: conversation?.asPanelReadsIt,
            startingAgent: starting?.agent,
            startingFolderID: starting?.folderID,
            newChat: conversation == nil && starting == nil ? newChat(panelID) : nil,
            attachedNoteTitle: setsGoal || conversation?.id != chatPanels.primary.conversationID
                ? nil : sharedWorkspace(for: panelID)?.sharedLabel,
            draft: draftsByConversationID[draftKey, default: ""],
            attachments: attachmentDraftsByConversation[draftKey] ?? [],
            citations: citationsByConversation[draftKey] ?? [],
            pendingSend: starting?.pending ?? pendingSends[draftKey],
            startsComposerCollapsed: panelID != .primary,
            showsClosePanel: chatPanels.canClosePanel(panelID),
            showsAddPanel: chatPanels.canAddPanel(from: panelID),
            focusRequestGeneration: focusRequestGeneration,
            isActivePanel: chatPanels.activePanelID == panelID
        )
    }

    /// The chat last drawn in a panel.
    private func shownConversationID(in panelID: ChatPanelID) -> String? {
        chatPanels.panel(id: panelID).flatMap { shownConversationIDs.ids[$0.viewID] ?? nil }
    }

    /// The chat a panel shows. A chosen chat replaces the one on screen, or
    /// the panel's empty state, once its first view has arrived, so the
    /// transcript changes in one step instead of showing an empty chat first.
    private func conversation(
        for panelID: ChatPanelID
    ) -> WorkspaceConversationRecord? {
        guard let panel = chatPanels.panel(id: panelID), let conversationID = panel.conversationID else {
            return nil
        }
        let chosen = conversations.first { $0.id == conversationID }
        guard let shownID = shownConversationIDs.ids[panel.viewID], shownID != conversationID,
              !model.sessions.session(for: conversationID).hasLoaded else { return chosen }
        guard let shownID else { return nil }
        return conversations.first { $0.id == shownID } ?? chosen
    }

    private func agent(
        for conversation: WorkspaceConversationRecord?
    ) -> WorkspaceAgent? {
        guard let agentID = conversation?.agentID else { return nil }
        return agents.first { $0.id == agentID }
    }

    private func draftBinding(for conversationID: String) -> Binding<String> {
        Binding(
            get: { draftsByConversationID[conversationID, default: ""] },
            set: { draftsByConversationID[conversationID] = $0 }
        )
    }

    /// Moves the active panel; false when there is nowhere to move between panels.
    private func navigatePanels(_ direction: ChatPanelDirection) -> Bool {
        guard chatPanels.hasAuxiliaryPanels, !chatPanels.assetPresented else { return false }
        _ = onNavigatePanel(direction)
        return true
    }

    private func handleComposerNavigation(
        _ direction: ComposerNavigationDirection
    ) -> Bool {
        let panelDirection: ChatPanelDirection = switch direction {
        case .left: .left
        case .right: .right
        case .up: .up
        case .down: .down
        }
        return onNavigatePanel(panelDirection)
    }

    private func chatWidth(for totalWidth: CGFloat) -> CGFloat {
        let contentWidth = max(1, totalWidth - WovenMetrics.separatorWidth)
        let bounds = chatWidthBounds(totalWidth: totalWidth)
        let normalized = min(max(chatWidthPercent, bounds.lowerBound), bounds.upperBound)
        return contentWidth * CGFloat(normalized / 100)
    }
}

struct ChatPanelGrid<Content: View>: View {
    @Environment(\.wovenTheme) private var theme
    let state: ChatPanelState
    /// The asset pane shows: the primary panel alone has the chats' place.
    let primaryOnly: Bool
    @ViewBuilder let content: (ChatPanelID) -> Content

    var body: some View {
        let rows = primaryOnly ? [] : state.auxiliaryRows.map(\.count)
        // One list keyed by panel: a panel keeps its place in the hierarchy,
        // and its hosting view, when panels open or close around it.
        ChatPanelGridLayout(rows: rows) {
            ForEach(primaryOnly ? [state.primary] : state.panels, id: \.viewID) { panel in
                content(panel.id)
            }
            ForEach(0..<ChatPanelGridLayout.dividerCount(rows: rows), id: \.self) { _ in
                divider
            }
        }
    }

    private var divider: some View {
        Rectangle()
            .fill(theme.palette.border)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }
}

/// A move of a chat, with the person's answers to its server's questions so far, and
/// the question waiting for an answer.
private struct ConversationMove {
    let conversationID: String
    let machineID: String
    let folderID: String?
    var clone = false
    var keepGoing: Bool?
    var question = ""
    var reason: ProtocolError.Code?

    func asking(_ question: String, reason: ProtocolError.Code) -> ConversationMove {
        var move = self
        move.question = question
        move.reason = reason
        return move
    }

    func answering(clone: Bool? = nil, keepGoing: Bool? = nil) -> ConversationMove {
        var move = self
        if let clone { move.clone = clone }
        if let keepGoing { move.keepGoing = keepGoing }
        return move
    }
}
