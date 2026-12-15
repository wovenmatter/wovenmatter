import AppKit
import SwiftUI

struct PanelControlButton: View {
    /// As wide as the margin beside the transcript's column, which it sits in.
    static let size: CGFloat = 32

    let glyph: LucideGlyph
    let accessibilityLabel: String
    let help: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            LucideIcon(glyph: glyph, size: 18)
                .frame(width: Self.size, height: Self.size)
                .contentShape(Rectangle())
        }
        .buttonStyle(WovenIconButtonStyle())
        .accessibilityLabel(accessibilityLabel)
        .help(help)
    }
}

/// A project in a composer's project picker.
struct ComposerProject: Identifiable, Equatable {
    let id: String
    let name: String
}

/// Someone a draft can "@": a name, and a word on what naming them does.
struct ComposerMention: Equatable {
    let name: String
    var detail: String?

    /// The text after the draft's last "@", when that "@" starts a word and the draft ends
    /// in it: what is being typed toward a name. Nil when no mention is being typed.
    static func query(in draft: String) -> String? {
        guard let at = draft.lastIndex(of: "@") else { return nil }
        if at > draft.startIndex {
            let before = draft[draft.index(before: at)]
            // An "@" inside a word (an email address) is not a mention.
            if before.isLetter || before.isNumber || before == "_" { return nil }
        }
        let query = draft[draft.index(after: at)...]
        return query.contains(where: \.isNewline) || query.count > 80 ? nil : String(query)
    }

    /// The names the typed text could still become, best first: names it starts, then names
    /// with a later word it starts. Nothing once the text is one name in full and no other
    /// fits, so Return then sends the message.
    static func matching(_ draft: String, among mentions: [ComposerMention]) -> [ComposerMention] {
        guard !mentions.isEmpty, let query = query(in: draft) else { return [] }
        let needle = query.lowercased()
        if needle.isEmpty { return mentions }
        let starts = mentions.filter { $0.name.lowercased().hasPrefix(needle) }
        let within = mentions.filter { mention in
            let name = mention.name.lowercased()
            return !name.hasPrefix(needle) && name.split(separator: " ").dropFirst().contains { $0.hasPrefix(needle) }
        }
        let found = starts + within
        if found.count == 1, found[0].name.lowercased() == needle { return [] }
        return found
    }

    /// The draft with what was typed after its last "@" written out as `mention`.
    static func completing(_ draft: String, with mention: ComposerMention) -> String {
        guard query(in: draft) != nil, let at = draft.lastIndex(of: "@") else { return draft }
        return String(draft[..<at]) + "@\(mention.name) "
    }
}

/// One row of the list that typing "/" or "@" opens above the composer's controls.
private struct ComposerCompletion: Identifiable {
    enum Kind {
        case slash(SessionSlashCommand)
        case mention(ComposerMention)
    }
    let id: String
    let title: String
    let hint: String?
    let detail: String?
    let kind: Kind
}

struct ConversationComposer: View {
    /// Inset above and below the content; the bottom control row ends here.
    static let verticalPadding: CGFloat = 10

    let placeholder: String
    @Binding var draft: String
    let attachedNoteTitle: String?
    let attachments: [AgentMessageAttachmentDraft]
    /// Text cited from the chat's replies, sent as quotes before the message.
    var citations: [ConversationCitation] = []
    /// Edits the citation with an id, or with none removes it.
    var onChangeCitation: ((String, ConversationCitation?) -> Void)? = nil
    let agentTools: AgentToolsStore?
    /// The Tools menu shows but does not open, while the chat's tools can't be set yet.
    var toolsDisabled = false
    let sessionID: String?
    let supportsGoals: Bool
    let showsSessionControls: Bool
    let showsPermissionControl: Bool
    let sessionMetadataLoading: Bool
    let sessionMetadata: SessionSettings?
    var harnessLogo: HarnessLogo? = nil
    let sessionControlsDisabled: Bool
    /// The chat is still being started: its controls show what it will
    /// start with, as they will look, and take no clicks until it exists.
    var sessionControlsPending = false
    let sendDisabled: Bool
    let startsCollapsed: Bool
    @Binding var collapseOverride: Bool?
    let focusRequestGeneration: Int?
    let onActivate: () -> Void
    let onSelectModel: ((String) -> Void)?
    let onSelectThinking: ((String) -> Void)?
    let onSelectPermission: ((String) -> Void)?
    /// A speed of the current model, chosen in the model popout.
    var onSelectSpeed: ((String) -> Void)? = nil
    let onAttachmentAction: (ComposerAttachmentAction) -> Void
    let onRemoveAttachment: (String) -> Void
    let onOpenAttachment: (AgentFileAttachmentDraft) -> Void
    let onDropFiles: ([URL]) -> Bool
    let onCommandNavigation: (ComposerNavigationDirection) -> Bool
    let onSend: () -> Void
    var onStop: (() -> Void)? = nil
    var projectLabel: String? = nil
    /// The projects it can move to, in the sidebar's order.
    var projectChoices: [ComposerProject] = []
    var selectedProjectID: String? = nil
    var projectSelectionHelp = "Choose a project"
    var projectSelectionDisabled = true
    /// Why the project can't be changed.
    var projectFixedHelp = "The project is fixed after the first message."
    var deviceLabel: String? = nil
    var devices: [ComposerDevice] = []
    var selectedDeviceID: String? = nil
    var deviceSelectionDisabled = true
    /// Why the device can't be changed, when that isn't the first message.
    var deviceFixedHelp = "The device is fixed after the first message."
    var onSelectDevice: ((String) -> Void)? = nil
    var onSelectProject: ((String?) -> Void)? = nil
    /// A new chat in a git repository: whether it works in a new worktree
    /// rather than in its folder. Nil hides the choice.
    var worktree: Bool? = nil
    var worktreeSelectionDisabled = false
    var onSelectWorktree: ((Bool) -> Void)? = nil
    /// The harnesses of the chat's machine, under its models.
    var harnesses: [ComposerHarness] = []
    var onSelectHarness: ((ComposerHarness) -> Void)? = nil
    /// The Tools popover of a new chat, before it has a session.
    var newChatTools: NewChatTools? = nil
    /// When set, the add button goes straight to the upload action under this label.
    var directAttachmentLabel: String? = nil
    /// Offered Escape first, after slash commands. Returns whether it handled the key.
    var onEscapeKey: (() -> Bool)? = nil
    /// Who typing "@" can name here (the Forum's bots). Typing "@" lists them and narrows as
    /// the name is typed; picking one writes it out. Empty: "@" is ordinary text.
    var mentions: [ComposerMention] = []
    @Environment(\.wovenTheme) private var theme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.conversationTaskProgress) private var taskProgress
    @Environment(\.conversationTranscriptState) private var transcriptState
    @Environment(\.openImageViewer) private var openImageViewer
    @State private var localTasksExpanded = false
    @State private var selectedSlashCommandID: String?
    @State private var slashCommandsDismissed = false
    @State private var slashNavigationRequest = 0
    @State private var completionRequest = 0
    @State private var caretAtEnd = true
    @State private var focused = false
    @State private var focus = ComposerFocus()
    @State private var dictationEditor = DictationEditor()
    @State private var dictationDraftID = UUID().uuidString
    @State private var openMenu: ComposerMenuKind?
    @State private var permitsNarrowExpandedControls = false

    private var isCollapsed: Bool {
        collapseOverride ?? startsCollapsed
    }

    static func worktreeLabel(_ worktree: Bool) -> String { worktree ? "New worktree" : "Local" }

    /// A picture opens over the window with the composer's other pictures;
    /// any other file opens as the composer's owner opens it.
    private func openAttachment(_ file: AgentFileAttachmentDraft) {
        let pictures = attachments.compactMap { attachment -> ImageViewerItem? in
            guard case .file(let draft) = attachment, draft.kind == .image else { return nil }
            return ImageViewerItem(file: draft.localURL, name: draft.fileName)
        }
        if file.kind == .image, let openImageViewer,
           let request = ImageViewerRequest(items: pictures, selected: ImageViewerItem(file: file.localURL).id) {
            openImageViewer(request)
        } else {
            onOpenAttachment(file)
        }
    }

    var body: some View {
        VStack(spacing: 6) {
            if let projectLabel {
                HStack(spacing: 6) {
                    Menu {
                        Button("No project") { onSelectProject?(nil) }
                            .disabled(selectedProjectID == nil)
                        if !projectChoices.isEmpty {
                            Section("Projects") {
                                ForEach(projectChoices) { project in
                                    Button(project.name) { onSelectProject?(project.id) }
                                        .disabled(selectedProjectID == project.id)
                                }
                            }
                        }
                    } label: {
                        Label(projectLabel, systemImage: "folder")
                            .font(.system(size: 11.5, weight: .medium))
                            .lineLimit(1)
                    }
                    .menuStyle(.borderlessButton)
                    .menuIndicator(projectSelectionDisabled || onSelectProject == nil ? .hidden : .visible)
                    .fixedSize(horizontal: false, vertical: true)
                    .disabled(projectSelectionDisabled || onSelectProject == nil)
                    .help(projectSelectionDisabled ? projectFixedHelp : projectSelectionHelp)
                    .accessibilityLabel("Chat project: \(projectLabel)")
                    if let deviceLabel {
                        Menu {
                            ForEach(devices) { device in
                                Button { onSelectDevice?(device.id) } label: {
                                    if device.id == selectedDeviceID {
                                        Label(device.name, systemImage: "checkmark")
                                    } else {
                                        Text(device.name)
                                    }
                                }
                                .disabled(device.id == selectedDeviceID || !device.available)
                            }
                        } label: {
                            Label(deviceLabel, systemImage: "desktopcomputer")
                                .font(.system(size: 11.5, weight: .medium))
                                .lineLimit(1)
                        }
                        .menuStyle(.borderlessButton)
                        .menuIndicator(deviceSelectionDisabled ? .hidden : .visible)
                        .fixedSize(horizontal: false, vertical: true)
                        .disabled(deviceSelectionDisabled)
                        .help(deviceSelectionDisabled ? deviceFixedHelp : "Choose the device this chat runs on")
                        .accessibilityLabel("Chat device: \(deviceLabel)")
                    }
                    if let worktree {
                        Menu {
                            ForEach([false, true], id: \.self) { choice in
                                Button { onSelectWorktree?(choice) } label: {
                                    if choice == worktree {
                                        Label(Self.worktreeLabel(choice), systemImage: "checkmark")
                                    } else {
                                        Text(Self.worktreeLabel(choice))
                                    }
                                }
                                .disabled(choice == worktree)
                            }
                        } label: {
                            Label(Self.worktreeLabel(worktree), systemImage: "arrow.triangle.branch")
                                .font(.system(size: 11.5, weight: .medium))
                                .lineLimit(1)
                        }
                        .menuStyle(.borderlessButton)
                        .menuIndicator(worktreeSelectionDisabled ? .hidden : .visible)
                        .fixedSize(horizontal: false, vertical: true)
                        .disabled(worktreeSelectionDisabled)
                        .help("Choose where this chat works")
                        .accessibilityLabel("Chat works in: \(Self.worktreeLabel(worktree))")
                    }
                    Spacer(minLength: 0)
                }
            }
            if let attachedNoteTitle {
                HStack(spacing: 6) {
                    Image(systemName: "doc.text")
                    Text(attachedNoteTitle)
                        .lineLimit(1)
                    Text("shared on send")
                        .foregroundStyle(WovenPalette.mutedForeground)
                    Spacer(minLength: 0)
                }
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(WovenPalette.foreground)
                .accessibilityLabel("\(attachedNoteTitle) shared with the agent when you send")
            }
            if !attachments.isEmpty || !citations.isEmpty {
                ScrollView(.horizontal) {
                    HStack(spacing: 7) {
                        ForEach(citations) { citation in
                            ConversationCitationChip(citation: citation) { onChangeCitation?(citation.id, $0) }
                        }
                        ForEach(attachments) { attachment in
                            DraftAttachmentChip(
                                attachment: attachment,
                                onRemove: { onRemoveAttachment(attachment.id) },
                                onOpen: {
                                    if case .file(let file) = attachment { openAttachment(file) }
                                }
                            )
                        }
                    }
                }
                .scrollIndicators(.never)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            // Keep the same native editor through animated layout changes.
            HStack(alignment: .bottom, spacing: 2) {
                composerTextEditor(maximumVisibleLines: isCollapsed ? 3 : 7)
                if isCollapsed { collapsedControls }
            }

            if showsCompletions {
                completionPicker
            }

            if !isCollapsed {
                ViewThatFits(in: .horizontal) {
                    // Compare whole rows so a label's intrinsic width cannot
                    // skip straight from truncation to the compact fallback.
                    regularControls(permissionLabel: .full)
                    if showsSessionControls && showsPermissionControl {
                        if permissionLabels.short != nil {
                            regularControls(permissionLabel: .short)
                        }
                        regularControls(permissionLabel: .icon)
                    }
                    compactControls
                        .onAppear {
                            if permitsNarrowExpandedControls {
                                permitsNarrowExpandedControls = false
                            } else {
                                collapseOverride = true
                            }
                        }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 12)
        .padding(.vertical, Self.verticalPadding)
        .glassEffect(
            .regular,
            in: RoundedRectangle(
                cornerRadius: WovenMetrics.composerRadius,
                style: .continuous
            )
        )
        .conversationGlassSnapshot(radius: WovenMetrics.composerRadius)
        .overlay {
            RoundedRectangle(cornerRadius: WovenMetrics.composerRadius, style: .continuous)
                .stroke(WovenPalette.foreground.opacity(0.06), lineWidth: 1)
        }
        .shadow(
            color: focused ? WovenPalette.primary.opacity(0.18) : WovenPalette.foreground.opacity(0.04),
            radius: focused ? 14 : 2,
            y: focused ? 8 : 1
        )
        .background {
            RoundedRectangle(cornerRadius: WovenMetrics.composerRadius, style: .continuous)
                .fill(.clear)
                .contentShape(
                    RoundedRectangle(cornerRadius: WovenMetrics.composerRadius, style: .continuous)
                )
                .onTapGesture {
                    openMenu = nil
                    focus.request(true)
                }
        }
        .background { ComposerDropTarget(onAttachFiles: attachFiles) }
        .conversationTasksBadge(taskProgress, isExpanded: Binding(
            get: { transcriptState?.tasksExpanded ?? localTasksExpanded },
            set: { if let transcriptState { transcriptState.tasksExpanded = $0 } else { localTasksExpanded = $0 } }
        ), onInteraction: {
            onActivate()
            focus.request(true)
        })
        .background {
            ComposerClickAwayMonitor(isActive: focused || openMenu != nil) {
                focus.request(false)
                openMenu = nil
            }
            .allowsHitTesting(false)
        }
        .onExitCommand {
            if !dismissCompletions() {
                focus.request(false)
                openMenu = nil
            }
        }
        .onChange(of: draft) { _, _ in
            slashCommandsDismissed = false
            selectedSlashCommandID = nil
        }
        .onChange(of: focusRequestGeneration, initial: true) { _, generation in
            focus.requestOnce(generation)
        }
        .onChange(of: focused) { _, isFocused in
            if isFocused {
                onActivate()
            }
        }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.15), value: openMenu)
    }

    private func composerTextEditor(maximumVisibleLines: Int) -> some View {
        ComposerTextEditor(
            text: $draft,
            isFocused: $focused,
            focus: focus,
            placeholder: placeholder,
            maximumVisibleLines: maximumVisibleLines,
            onSubmit: {
                if applySelectedCompletionIfNeeded() { return }
                if canSend { onSend() }
            },
            onTab: applySelectedCompletionIfNeeded,
            onCommandNavigation: onCommandNavigation,
            onMoveSelection: moveCompletionSelection,
            onEscape: { dismissCompletions() || onEscapeKey?() == true },
            completionRequest: $completionRequest,
            onCaretAtEndChange: { caretAtEnd = $0 },
            onAttachFiles: attachFiles,
            dictationEditor: dictationEditor,
            dictationIdentity: sessionID ?? dictationDraftID
        )
        .frame(
            minWidth: 0,
            maxWidth: .infinity,
            minHeight: isCollapsed ? 36 : 32,
            alignment: .topLeading
        )
        .simultaneousGesture(TapGesture().onEnded { openMenu = nil })
    }

    private func attachFiles(_ urls: [URL]) -> Bool {
        onActivate()
        return onDropFiles(urls)
    }

    private var canSend: Bool {
        !sendDisabled
            && (!draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                || !attachments.isEmpty || !citations.isEmpty)
    }

    private var slashQuery: String? {
        guard draft.hasPrefix("/"), !draft.contains(where: \.isWhitespace) else { return nil }
        return String(draft.dropFirst())
    }

    private var matchingSlashCommands: [SessionSlashCommand] {
        guard let query = slashQuery else { return [] }
        let goalCommands = supportsGoals
            ? [SessionSlashCommand(name: "goal", detail: "Ask the agent to pursue a goal", argumentHint: "objective")] : []
        let commands = goalCommands + (sessionMetadata?.slashCommands ?? []).filter {
            !supportsGoals || $0.name.lowercased() != "goal"
        }
        let needle = query.lowercased()
        return commands.filter { command in
            needle.isEmpty || command.name.lowercased().hasPrefix(needle)
        }
    }

    /// What typing has narrowed to: slash commands at the start of a draft, else the names
    /// an "@" at the end of it could become.
    private var completions: [ComposerCompletion] {
        if slashQuery != nil {
            return matchingSlashCommands.map {
                ComposerCompletion(id: $0.id, title: "/\($0.name)", hint: $0.argumentHint, detail: $0.detail, kind: .slash($0))
            }
        }
        return ComposerMention.matching(draft, among: mentions).map {
            ComposerCompletion(id: "@" + $0.name, title: "@\($0.name)", hint: nil, detail: $0.detail, kind: .mention($0))
        }
    }

    private var showsCompletions: Bool {
        focused && caretAtEnd && !slashCommandsDismissed && !completions.isEmpty
    }

    private var selectedCompletion: ComposerCompletion? {
        let all = completions
        return all.first { $0.id == selectedSlashCommandID } ?? all.first
    }

    private var completionPicker: some View {
        let all = completions
        return ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(all) { item in
                        Button {
                            apply(item)
                        } label: {
                            HStack(spacing: 8) {
                                Text(verbatim: item.title)
                                    .font(.system(size: 12.5, weight: .medium))
                                    .foregroundStyle(WovenPalette.foreground)
                                if let hint = item.hint, !hint.isEmpty {
                                    Text(hint)
                                        .font(.system(size: 11.5, design: .monospaced))
                                        .foregroundStyle(WovenPalette.mutedForeground)
                                        .lineLimit(1)
                                }
                                if let detail = item.detail, !detail.isEmpty {
                                    Text(detail)
                                        .font(.system(size: 11.5))
                                        .foregroundStyle(WovenPalette.mutedForeground)
                                        .lineLimit(1)
                                }
                                Spacer(minLength: 0)
                            }
                            .padding(.horizontal, 10)
                            .frame(height: 32)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .background(
                            selectedCompletion?.id == item.id ? theme.palette.themeSoft : .clear,
                            in: RoundedRectangle(cornerRadius: 8, style: .continuous)
                        )
                        .onHover { hovering in
                            if hovering { selectedSlashCommandID = item.id }
                        }
                        .accessibilityLabel(item.title)
                        .accessibilityValue(selectedCompletion?.id == item.id ? "Selected" : "")
                        .id(item.id)
                    }
                }
            }
            .scrollIndicators(.never)
            .frame(height: min(CGFloat(all.count) * 32, 224))
            .onChange(of: slashNavigationRequest) { _, _ in
                if let item = selectedCompletion {
                    proxy.scrollTo(item.id)
                }
            }
            .onChange(of: all.map(\.id)) { _, ids in
                if let first = ids.first {
                    proxy.scrollTo(first, anchor: .top)
                }
            }
        }
    }

    private func moveCompletionSelection(_ direction: Int) -> Bool {
        guard showsCompletions else { return false }
        let all = completions
        let current = all.firstIndex { $0.id == selectedCompletion?.id } ?? 0
        let next = min(max(current + direction, 0), all.count - 1)
        selectedSlashCommandID = all[next].id
        slashNavigationRequest += 1
        return true
    }

    private func dismissCompletions() -> Bool {
        guard showsCompletions else { return false }
        slashCommandsDismissed = true
        return true
    }

    private func applySelectedCompletionIfNeeded() -> Bool {
        guard showsCompletions, let item = selectedCompletion else { return false }
        apply(item)
        return true
    }

    private func apply(_ item: ComposerCompletion) {
        switch item.kind {
        case .slash(let command): draft = "/\(command.name) "
        case .mention(let mention): draft = ComposerMention.completing(draft, with: mention)
        }
        completionRequest += 1
        focus.request(true)
        openMenu = nil
    }

    private func composerIconButton(
        icon: LucideGlyph,
        accessibilityLabel: String,
        menu: ComposerMenuKind
    ) -> some View {
        Button {
            onActivate()
            focus.request(false)
            openMenu = openMenu == menu ? nil : menu
        } label: {
            LucideIcon(glyph: icon, size: 16)
                .frame(width: 36, height: 36)
                .contentShape(Circle())
        }
        .buttonStyle(ComposerControlButtonStyle())
        .accessibilityLabel(accessibilityLabel)
        .accessibilityValue(openMenu == menu ? "Expanded" : "Collapsed")
        .help(accessibilityLabel)
    }

    /// Shown for every chat with tools, and opens once the chat can be changed.
    @ViewBuilder
    private var toolsControl: some View {
        if let agentTools {
            let unavailable = newChatTools == nil && (toolsDisabled || sessionControlsPending || sessionID == nil)
            Button {
                guard !unavailable else { return }
                onActivate()
                focus.request(false)
                openMenu = openMenu == .tools ? nil : .tools
            } label: {
                HStack(spacing: 3) {
                    Text("Tools").font(.system(size: 11.5, weight: .medium))
                    Image(systemName: "chevron.down").font(.system(size: 8, weight: .semibold))
                }.padding(.horizontal, 6).frame(height: 36)
            }
            .buttonStyle(ComposerControlButtonStyle())
            .disabled(unavailable)
            .accessibilityLabel("Session tools")
            .accessibilityValue(openMenu == .tools ? "Expanded" : "Collapsed")
            .popover(isPresented: Binding(get: { openMenu == .tools && (sessionID != nil || newChatTools != nil) },
                                          set: { if !$0, openMenu == .tools { openMenu = nil } })) {
                if let newChatTools { NewChatToolsMenu(tools: newChatTools) }
                else if let sessionID { WorkspaceSessionToolsMenu(tools: agentTools, sessionID: sessionID) }
            }
            .debugRequest("tools-menu") { if !unavailable { openMenu = .tools } }
        }
    }

    private func regularControls(permissionLabel: ComposerPermissionLabel) -> some View {
        HStack(spacing: 4) {
            attachmentControl

            if showsSessionControls {
                sessionMenu(
                    kind: .model,
                    icon: .cpu,
                    title: sessionMetadata?.model.map { SessionOptionMetadata.modelButtonLabel(id: $0, metadata: sessionMetadata?.modelOptionMetadata[$0]) } ?? "Model",
                    menuTitle: "Model",
                    accessibilityLabel: "Choose session model",
                    options: sessionMetadata?.selectableModels ?? [],
                    selection: sessionMetadata?.model,
                    optionMetadata: sessionMetadata?.modelOptionMetadata ?? [:],
                    action: onSelectModel
                )
                if showsThinkingControl {
                    sessionMenu(
                        kind: .thinking,
                        icon: .brain,
                        title: sessionMetadata?.thinking.map { sessionMetadata?.thinkingOptionMetadata[$0]?.name ?? sessionThinkingLabel($0) } ?? "Thinking",
                        menuTitle: "Thinking Level",
                        accessibilityLabel: "Choose thinking level",
                        options: sessionMetadata?.selectableThinkingLevels ?? [],
                        selection: sessionMetadata?.thinking,
                        optionMetadata: sessionMetadata?.thinkingOptionMetadata ?? [:],
                        capitalizeOptions: true,
                        action: onSelectThinking
                    )
                }
                if showsPermissionControl {
                    permissionMenu(label: permissionLabel)
                }
            }
            toolsControl

            Spacer(minLength: 8)
            collapseControl
            voiceControl
            sendControl
        }
        .onAppear {
            if permitsNarrowExpandedControls {
                permitsNarrowExpandedControls = false
            }
        }
    }

    private var compactControls: some View {
        HStack(spacing: 4) {
            HStack(spacing: 4) {
                attachmentControl
                if showsSessionControls {
                    compactSessionMenu(
                        kind: .model,
                        icon: .cpu,
                        title: sessionMetadata?.model.map { SessionOptionMetadata.modelButtonLabel(id: $0, metadata: sessionMetadata?.modelOptionMetadata[$0]) } ?? "Model",
                        menuTitle: "Model",
                        accessibilityLabel: "Choose session model",
                        options: sessionMetadata?.selectableModels ?? [],
                        selection: sessionMetadata?.model,
                        optionMetadata: sessionMetadata?.modelOptionMetadata ?? [:],
                        action: onSelectModel
                    )
                    if showsThinkingControl {
                        compactSessionMenu(
                            kind: .thinking,
                            icon: .brain,
                            title: sessionMetadata?.thinking.map { sessionMetadata?.thinkingOptionMetadata[$0]?.name ?? sessionThinkingLabel($0) } ?? "Thinking",
                            menuTitle: "Thinking Level",
                            accessibilityLabel: "Choose thinking level",
                            options: sessionMetadata?.selectableThinkingLevels ?? [],
                            selection: sessionMetadata?.thinking,
                            optionMetadata: sessionMetadata?.thinkingOptionMetadata ?? [:],
                            capitalizeOptions: true,
                            action: onSelectThinking
                        )
                    }
                    if showsPermissionControl {
                        permissionMenu(label: .compact)
                    }
                }
                toolsControl
            }

            Spacer(minLength: 8)
            collapseControl
            voiceControl
            sendControl
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var collapsedControls: some View {
        HStack(spacing: 4) {
            collapseControl
            voiceControl
            sendControl
        }
        .fixedSize(horizontal: true, vertical: false)
    }

    private var collapseControl: some View {
        Button {
            onActivate()
            openMenu = nil
            if isCollapsed {
                permitsNarrowExpandedControls = true
                collapseOverride = false
            } else {
                permitsNarrowExpandedControls = false
                collapseOverride = true
            }
        } label: {
            LucideIcon(glyph: .chevronDown, size: 18)
                .rotationEffect(.degrees(isCollapsed ? 180 : 0))
                .frame(width: 36, height: 36)
                .contentShape(Circle())
        }
        .buttonStyle(ComposerControlButtonStyle())
        .accessibilityLabel(isCollapsed ? "Expand composer" : "Collapse composer")
        .accessibilityValue(isCollapsed ? "Collapsed" : "Expanded")
        .help(isCollapsed ? "Expand composer" : "Collapse composer")
    }

    @ViewBuilder private var attachmentControl: some View {
        if let directAttachmentLabel {
            Button {
                onActivate()
                focus.request(false)
                openMenu = nil
                onAttachmentAction(.upload)
            } label: {
                LucideIcon(glyph: .plus, size: 16)
                    .frame(width: 36, height: 36)
                    .contentShape(Circle())
            }
            .buttonStyle(ComposerControlButtonStyle())
            .accessibilityLabel(directAttachmentLabel)
            .help(directAttachmentLabel)
        } else {
            attachmentMenuControl
        }
    }

    private var attachmentMenuControl: some View {
        composerIconButton(
            icon: .plus,
            accessibilityLabel: "Add files or photos",
            menu: .attachments
        )
        .overlay(alignment: .bottomLeading) {
            if openMenu == .attachments {
                ComposerAttachmentMenu { action in
                    openMenu = nil
                    onAttachmentAction(action)
                }
                .offset(y: -44)
                .transition(.opacity.combined(with: .scale(scale: 0.96, anchor: .bottomLeading)))
            }
        }
        .zIndex(openMenu == .attachments ? 3 : 0)
    }

    private var voiceControl: some View {
        DictationMicrophone(editor: dictationEditor, onActivate: onActivate)
    }

    private var sendControl: some View {
        let showsStop = onStop != nil && !canSend
        return Button {
            onActivate()
            if showsStop { onStop?() } else { onSend() }
        } label: {
            Group {
                if showsStop { Image(systemName: "stop.fill").font(.system(size: 12, weight: .semibold)) }
                else { LucideIcon(glyph: .arrowUp, size: 16) }
            }
                .foregroundStyle(WovenPalette.primaryForeground)
                .frame(width: 36, height: 36)
                .background(WovenPalette.primaryFill)
                .clipShape(Circle())
        }
        .buttonStyle(.plain)
        .disabled(!canSend && !showsStop)
        .opacity(canSend || showsStop ? 1 : 0.4)
        .accessibilityLabel(showsStop ? "Stop" : "Send")
    }

    private var permissionTitle: String {
        if sessionMetadataLoading { return "Loading permissions…" }
        return sessionMetadata?.permission.map {
            sessionMetadata?.permissionOptionMetadata[$0]?.name ?? $0
        } ?? "Permissions"
    }

    private var permissionLabels: ComposerPermissionTitles {
        ComposerPermissionTitles(title: permissionTitle)
    }

    @ViewBuilder
    private func permissionMenu(label: ComposerPermissionLabel) -> some View {
        let selection = sessionMetadata?.permission
        let metadata = sessionMetadata?.permissionOptionMetadata ?? [:]
        let title = permissionTitle
        if label == .compact {
            compactSessionMenu(
                kind: .permission,
                icon: .shieldCheck,
                title: title,
                menuTitle: "Permissions",
                accessibilityLabel: "Choose session permissions",
                options: sessionMetadata?.permissionOptions ?? [],
                selection: selection,
                optionMetadata: metadata,
                capitalizeOptions: true,
                action: onSelectPermission
            )
        } else {
            sessionMenu(
                kind: .permission,
                icon: .shieldCheck,
                title: title,
                inlineTitle: label == .short ? permissionLabels.short : permissionLabels.full,
                showsTitle: label != .icon,
                menuTitle: "Permissions",
                accessibilityLabel: "Choose session permissions",
                options: sessionMetadata?.permissionOptions ?? [],
                selection: selection,
                optionMetadata: metadata,
                capitalizeOptions: true,
                action: onSelectPermission
            )
        }
    }

    private func sessionMenuUnavailable(
        kind: ComposerMenuKind,
        options: [String],
        selection: String?,
        action: ((String) -> Void)?
    ) -> Bool {
        if sessionControlsDisabled { return true }
        // Keep unsupported permission controls discoverable without inventing choices.
        if kind == .permission { return sessionMetadataLoading }
        // Its harnesses can be chosen while the harness has reported no models.
        if kind == .model, onSelectHarness != nil, harnesses.count > 1 { return false }
        return options.isEmpty || action == nil
    }

    /// A model without thinking levels has no thinking control.
    /// A saved level shows by its name while the model's levels are not known yet.
    private var showsThinkingControl: Bool {
        sessionMetadataLoading || sessionMetadata?.selectableThinkingLevels.isEmpty == false || sessionMetadata?.thinking != nil
    }

    @ViewBuilder
    private func sessionMenuIcon(kind: ComposerMenuKind, glyph: LucideGlyph, size: CGFloat) -> some View {
        if kind == .model, let harnessLogo {
            HarnessLogoIcon(logo: harnessLogo, size: size)
        } else {
            // The shield's drawing is narrower than the brain's, so it takes more room to look the same size.
            LucideIcon(glyph: glyph, size: kind == .permission ? size + 2 : size)
        }
    }

    private func compactSessionMenu(
        kind: ComposerMenuKind,
        icon: LucideGlyph,
        title: String,
        menuTitle: String,
        accessibilityLabel: String,
        options: [String],
        selection: String?,
        optionMetadata: [String: SessionOptionMetadata] = [:],
        capitalizeOptions: Bool = false,
        action: ((String) -> Void)?
    ) -> some View {
        sessionMenuPresentation(
            sessionMenuButton(kind: kind, options: options, selection: selection, action: action) {
                sessionMenuIcon(kind: kind, glyph: icon, size: 16)
                    .frame(width: 36, height: 36)
                    .contentShape(Circle())
            },
            kind: kind,
            title: title,
            menuTitle: menuTitle,
            accessibilityLabel: accessibilityLabel,
            options: options,
            selection: selection,
            optionMetadata: optionMetadata,
            capitalizeOptions: capitalizeOptions,
            action: action
        )
    }

    private func sessionMenu(
        kind: ComposerMenuKind,
        icon: LucideGlyph,
        title: String,
        inlineTitle: String? = nil,
        showsTitle: Bool = true,
        menuTitle: String,
        accessibilityLabel: String,
        options: [String],
        selection: String?,
        optionMetadata: [String: SessionOptionMetadata] = [:],
        capitalizeOptions: Bool = false,
        action: ((String) -> Void)?
    ) -> some View {
        sessionMenuPresentation(
            sessionMenuButton(kind: kind, options: options, selection: selection, action: action) {
                ComposerSessionLabel(
                    title: showsTitle ? inlineTitle ?? title : nil,
                    maximumTitleWidth: kind == .thinking ? 64 : nil
                ) {
                    sessionMenuIcon(kind: kind, glyph: icon, size: 14)
                }
            }
            .fixedSize(horizontal: true, vertical: false),
            kind: kind,
            title: title,
            menuTitle: menuTitle,
            accessibilityLabel: accessibilityLabel,
            options: options,
            selection: selection,
            optionMetadata: optionMetadata,
            capitalizeOptions: capitalizeOptions,
            action: action
        )
    }

    private func sessionMenuButton<Label: View>(
        kind: ComposerMenuKind,
        options: [String],
        selection: String?,
        action: ((String) -> Void)?,
        @ViewBuilder label: () -> Label
    ) -> some View {
        let unavailable = sessionMenuUnavailable(
            kind: kind, options: options, selection: selection, action: action
        )
        let menuLabel = label()
        let pending = sessionControlsPending
        return Button {
            guard !unavailable, !pending else { return }
            onActivate()
            focus.request(false)
            openMenu = openMenu == kind ? nil : kind
        } label: {
            menuLabel
        }
        .buttonStyle(ComposerControlButtonStyle())
        .disabled(unavailable || pending)
        .opacity(unavailable ? 0.4 : 1)
    }

    private func sessionMenuPresentation<Content: View>(
        _ button: Content,
        kind: ComposerMenuKind,
        title: String,
        menuTitle: String,
        accessibilityLabel: String,
        options: [String],
        selection: String?,
        optionMetadata: [String: SessionOptionMetadata],
        capitalizeOptions: Bool,
        action: ((String) -> Void)?
    ) -> some View {
        button
            .accessibilityLabel(accessibilityLabel)
            .accessibilityValue("\(title), \(openMenu == kind ? "Expanded" : "Collapsed")")
            .help(kind == .model ? title : [title, selection, selection.flatMap { optionMetadata[$0]?.description }]
                .compactMap { $0 }.joined(separator: "\n"))
            .popover(isPresented: Binding(
                get: { openMenu == kind },
                set: { if !$0, openMenu == kind { openMenu = nil } }
            ), arrowEdge: .bottom) {
                ComposerOptionMenu(
                    title: menuTitle,
                    options: options,
                    selection: selection,
                    capitalizeOptions: capitalizeOptions,
                    optionMetadata: optionMetadata,
                    showsDescriptions: kind == .permission,
                    emptyMessage: kind == .permission
                        ? "This harness has not reported native permission choices."
                        : kind == .model ? (sessionMetadataLoading ? "Loading models…" : "This harness has not reported any models.") : nil,
                    speeds: kind == .model && onSelectSpeed != nil ? sessionMetadata?.speeds ?? [] : [],
                    speed: sessionMetadata?.speed,
                    speedMetadata: sessionMetadata?.speedOptionMetadata ?? [:],
                    onSelectSpeed: { onSelectSpeed?($0) },
                    harnesses: kind == .model ? harnesses : [],
                    onSelectHarness: { harness in
                        if case .available = harness.state {} else { openMenu = nil }
                        onSelectHarness?(harness)
                    }
                ) { option in
                    openMenu = nil
                    action?(option)
                }
            }
            .zIndex(openMenu == kind ? 3 : 0)
            // `model-menu` opens the model menu, with its harnesses.
            .debugRequest(kind == .model ? "model-menu" : "") { openMenu = kind }
    }
}

struct ComposerClickAwayMonitor: NSViewRepresentable {
    let isActive: Bool
    let onClickAway: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeNSView(context: Context) -> NSView {
        let view = NSView(frame: .zero)
        context.coordinator.update(view: view, isActive: isActive, onClickAway: onClickAway)
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        context.coordinator.update(view: nsView, isActive: isActive, onClickAway: onClickAway)
    }

    static func dismantleNSView(_ nsView: NSView, coordinator: Coordinator) {
        coordinator.stop()
    }

    @MainActor
    final class Coordinator {
        private weak var view: NSView?
        private var eventMonitor: Any?
        private var onClickAway: () -> Void = {}

        func update(view: NSView, isActive: Bool, onClickAway: @escaping () -> Void) {
            self.view = view
            self.onClickAway = onClickAway

            if isActive, eventMonitor == nil {
                eventMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) {
                    [weak self] event in
                    // A composer kept hidden with its chat is not clicked away from.
                    guard let self,
                          let view = self.view,
                          event.window === view.window,
                          !view.isHiddenOrHasHiddenAncestor
                    else { return event }

                    let point = view.convert(event.locationInWindow, from: nil)
                    guard !view.bounds.contains(point) else { return event }

                    DispatchQueue.main.async { [weak self] in
                        self?.onClickAway()
                    }
                    return event
                }
            } else if !isActive {
                stop()
            }
        }

        func stop() {
            if let eventMonitor {
                NSEvent.removeMonitor(eventMonitor)
                self.eventMonitor = nil
            }
        }
    }
}

enum ComposerMenuKind {
    case tools
    case attachments
    case model
    case thinking
    case permission
}

enum ComposerAttachmentAction {
    case upload
    case note
    case conversation
}

enum AttachmentPickerKind: String, Identifiable {
    case note
    case conversation

    var id: String { rawValue }
}

struct DraftAttachmentChip: View {
    let attachment: AgentMessageAttachmentDraft
    let onRemove: () -> Void
    let onOpen: () -> Void

    var body: some View {
        HStack(spacing: 7) {
            if case .file = attachment {
                Button(action: onOpen) { attachmentLabel }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Open \(attachment.displayName)")
                    .help("Open \(attachment.displayName)")
            } else {
                attachmentLabel
            }
            Button(action: onRemove) {
                Image(systemName: "xmark")
                    .font(.system(size: 9, weight: .bold))
                    .frame(width: 18, height: 18)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Remove \(attachment.displayName)")
        }
        .padding(.leading, 6)
        .padding(.trailing, 5)
        .frame(height: 34)
        .background(WovenPalette.foreground.opacity(0.055))
        .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
    }

    private var attachmentLabel: some View {
        HStack(spacing: 7) {
            preview
            Text(attachment.displayName)
                .font(.system(size: 11.5, weight: .medium))
                .lineLimit(1)
        }
        .frame(height: 34)
        .contentShape(Rectangle())
    }

    @ViewBuilder
    private var preview: some View {
        switch attachment {
        case .file(let file):
            if file.kind == .image, let image = NSImage(contentsOf: file.localURL) {
                Image(nsImage: image)
                    .resizable()
                    .scaledToFill()
                    .frame(width: 25, height: 25)
                    .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
            } else {
                Image(systemName: "doc")
                    .foregroundStyle(WovenPalette.primary)
                    .frame(width: 25, height: 25)
            }
        case .reference(let reference):
            Image(systemName: reference.kind == .note ? "note.text" : "bubble.left.and.bubble.right")
                .foregroundStyle(WovenPalette.primary)
                .frame(width: 25, height: 25)
        }
    }
}

private enum ComposerPermissionLabel {
    case full, short, icon, compact
}

private struct ComposerPermissionTitles {
    let full: String
    let short: String?

    init(title: String) {
        let normalized = title.lowercased()
            .replacingOccurrences(of: "-", with: " ")
            .split(whereSeparator: \.isWhitespace).joined(separator: " ")
        let labels: (String, String?)
        switch normalized {
        case "full access": labels = ("Full Access", "Full")
        case "auto": labels = ("Auto", nil)
        case "loading permissions…": labels = ("Loading Permissions", "Loading")
        default: labels = (title, nil)
        }
        full = labels.0
        short = labels.1
    }
}

private struct ComposerSessionLabel<Icon: View>: View {
    let title: String?
    var maximumTitleWidth: CGFloat? = nil
    @ViewBuilder let icon: () -> Icon

    var body: some View {
        HStack(spacing: 8) {
            icon()
            if let title {
                Text(title)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .fixedSize(horizontal: maximumTitleWidth == nil, vertical: false)
                    .frame(maxWidth: maximumTitleWidth)
            }
            LucideIcon(glyph: .chevronDown, size: 14)
        }
        .font(.system(size: 12, weight: .medium))
        .padding(.horizontal, 10)
        .frame(height: 36)
        .contentShape(Capsule())
    }
}

struct ComposerControlButtonStyle: ButtonStyle {
    @State private var hovered = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundStyle(
                hovered ? WovenPalette.primary : WovenPalette.mutedForeground
            )
            .onHover { hovered = $0 }
            .animation(.easeOut(duration: 0.14), value: hovered)
    }
}

struct ComposerAttachmentMenu: View {
    let onSelect: (ComposerAttachmentAction) -> Void

    var body: some View {
        VStack(spacing: 2) {
            menuRow(icon: .upload, title: "Upload photos or files", action: .upload)
            menuRow(icon: .fileText, title: "Attach note", action: .note)
            menuRow(icon: .messageSquare, title: "Attach conversation", action: .conversation)
        }
        .padding(8)
        .frame(width: 224)
        .composerPopover()
    }

    private func menuRow(
        icon: LucideGlyph,
        title: String,
        action: ComposerAttachmentAction
    ) -> some View {
        ComposerPopoverRow(action: { onSelect(action) }) {
            HStack(spacing: 12) {
                LucideIcon(glyph: icon, size: 16)
                    .foregroundStyle(WovenPalette.primary)
                Text(title)
                    .lineLimit(1)
                Spacer(minLength: 0)
            }
            .font(.system(size: 13, weight: .medium))
            .foregroundStyle(WovenPalette.foreground)
            .padding(.horizontal, 12)
            .frame(height: 40)
        }
    }
}

struct AttachmentPicker: View {
    @Environment(\.dismiss) private var dismiss
    let kind: AttachmentPickerKind
    let notes: [WorkspaceNoteRecord]
    let conversations: [WorkspaceConversationRecord]
    let onSelectNote: (WorkspaceNoteRecord) -> Void
    let onSelectConversation: (WorkspaceConversationRecord) -> Void
    @State private var query = ""

    var body: some View {
        NavigationStack {
            List {
                if kind == .note {
                    ForEach(filteredNotes) { note in
                        Button { onSelectNote(note) } label: {
                            pickerRow(
                                icon: "note.text",
                                title: note.displayTitle,
                                detail: note.kind.displayName
                            )
                        }
                        .buttonStyle(.plain)
                    }
                } else {
                    ForEach(filteredConversations) { conversation in
                        Button { onSelectConversation(conversation) } label: {
                            pickerRow(
                                icon: "bubble.left.and.bubble.right",
                                title: conversation.title,
                                detail: conversation.runtimeKind?.displayName ?? "Conversation"
                            )
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            .scrollIndicators(.never)
            .overlay {
                if kind == .note && filteredNotes.isEmpty {
                    ContentUnavailableView(query.isEmpty ? "No notes yet" : "No matching notes", systemImage: "note.text",
                        description: Text(query.isEmpty ? "Create a note in your library, then attach it here." : "Try a different search."))
                }
            }
            .safeAreaInset(edge: .top) {
                WovenSearchField(text: $query, prompt: kind == .note ? "Search notes" : "Search conversations")
                    .padding(.horizontal)
                    .padding(.vertical, 8)
            }
            .navigationTitle(kind == .note ? "Attach note" : "Attach conversation")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
            }
        }
        .frame(minWidth: 460, minHeight: 420)
    }

    private var filteredNotes: [WorkspaceNoteRecord] {
        guard !query.isEmpty else { return notes }
        return notes.filter {
            $0.displayTitle.localizedCaseInsensitiveContains(query)

        }
    }

    private var filteredConversations: [WorkspaceConversationRecord] {
        guard !query.isEmpty else { return conversations }
        return conversations.filter {
            $0.title.localizedCaseInsensitiveContains(query)
                || ($0.runtimeKind?.displayName.localizedCaseInsensitiveContains(query) ?? false)
        }
    }

    private func pickerRow(icon: String, title: String, detail: String) -> some View {
        HStack(spacing: 11) {
            Image(systemName: icon)
                .foregroundStyle(WovenPalette.primary)
                .frame(width: 24)
            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .font(.system(size: 13.5, weight: .medium))
                    .foregroundStyle(WovenPalette.foreground)
                Text(detail.replacingOccurrences(of: "\n", with: " "))
                    .font(.system(size: 11.5))
                    .foregroundStyle(WovenPalette.mutedForeground)
                    .lineLimit(1)
            }
        }
        .contentShape(Rectangle())
        .padding(.vertical, 4)
    }
}

struct ComposerOptionMenu: View {
    let title: String
    let options: [String]
    let selection: String?
    let capitalizeOptions: Bool
    var optionMetadata: [String: SessionOptionMetadata] = [:]
    var showsDescriptions = false
    var emptyMessage: String? = nil
    /// The current model's speeds, standard first, under the models; empty
    /// when it has one.
    var speeds: [String] = []
    var speed: String? = nil
    var speedMetadata: [String: SessionOptionMetadata] = [:]
    var onSelectSpeed: (String) -> Void = { _ in }
    /// The chat machine's harnesses, under the models.
    var harnesses: [ComposerHarness] = []
    var onSelectHarness: (ComposerHarness) -> Void = { _ in }
    let onSelect: (String) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(WovenPalette.mutedForeground)
                .padding(.horizontal, 10)
                .padding(.vertical, 6)

            if options.isEmpty, let emptyMessage {
                Text(emptyMessage)
                    .font(.system(size: 12))
                    .foregroundStyle(WovenPalette.mutedForeground)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(10)
            } else {
                ScrollView {
                    LazyVStack(spacing: 2) {
                        ForEach(options, id: \.self) { option in
                            ComposerPopoverRow(action: { onSelect(option) }) {
                                HStack(spacing: 12) {
                                    VStack(alignment: .leading, spacing: 3) {
                                        Text(optionLabel(option))
                                            .lineLimit(isModelMenu ? nil : 1)
                                            .fixedSize(horizontal: false, vertical: true)
                                        if needsDisambiguation(option) {
                                            Text(disambiguationLabel(option))
                                                .font(.system(size: 10))
                                                .foregroundStyle(WovenPalette.mutedForeground)
                                                .lineLimit(isModelMenu ? nil : 1)
                                                .fixedSize(horizontal: false, vertical: true)
                                        }
                                        if showsDescriptions, let description = optionDescription(option) {
                                            Text(description)
                                                .font(.system(size: 11.5))
                                                .foregroundStyle(WovenPalette.mutedForeground)
                                                .lineLimit(3)
                                                .fixedSize(horizontal: false, vertical: true)
                                        }
                                    }
                                    Spacer(minLength: 0)
                                    if option == selection {
                                        LucideIcon(glyph: .check, size: 14)
                                            .foregroundStyle(WovenPalette.primary)
                                    }
                                }
                                .font(.system(size: 13))
                                .foregroundStyle(WovenPalette.foreground)
                                .padding(.horizontal, 10)
                                .frame(minHeight: rowHeight(option))
                                .help(optionHelp(option))
                                .accessibilityLabel(optionHelp(option))
                                .accessibilityValue(option == selection ? "Selected" : "")
                                .background(
                                    option == selection ? WovenPalette.muted.opacity(0.55) : .clear,
                                    in: RoundedRectangle(cornerRadius: 8, style: .continuous)
                                )
                            }
                        }
                    }
                }
                .scrollIndicators(.never)
                .frame(height: min(options.reduce(CGFloat(0)) { $0 + rowHeight($1) + 2 }, 248))
            }
            if speeds.count > 1 {
                Divider().padding(.horizontal, 4).padding(.vertical, 4)
                speedControl
            }
            if !harnesses.isEmpty {
                Divider().padding(.horizontal, 4).padding(.vertical, 4)
                ComposerHarnessRow(harnesses: harnesses, onSelect: onSelectHarness)
            }
        }
        .padding(6)
        .frame(width: showsDescriptions ? 320 : (isModelMenu ? 360 : 288))
        .composerPopover()
    }

    private var isModelMenu: Bool { !showsDescriptions && !capitalizeOptions }

    private func speedName(_ speed: String) -> String { speedMetadata[speed]?.name ?? speed.capitalized }

    /// The speeds as one choice, standard first.
    @ViewBuilder private var speedControl: some View {
        let selected = speeds.contains(speed ?? "") ? speed ?? speeds[0] : speeds[0]
        Text("Speed")
            .font(.system(size: 13, weight: .semibold))
            .foregroundStyle(WovenPalette.mutedForeground)
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
        ForEach(speeds, id: \.self) { option in
            ComposerPopoverRow(action: { if option != selected { onSelectSpeed(option) } }) {
                HStack(spacing: 12) {
                    Text(speedName(option))
                    Spacer(minLength: 0)
                    if option == selected {
                        LucideIcon(glyph: .check, size: 14)
                            .foregroundStyle(WovenPalette.primary)
                    }
                }
                .font(.system(size: 13))
                .foregroundStyle(WovenPalette.foreground)
                .padding(.horizontal, 10)
                .frame(minHeight: 38)
                .help(speedMetadata[option]?.description ?? "")
                .accessibilityLabel(speedName(option))
                .accessibilityValue(option == selected ? "Selected" : "")
                .background(
                    option == selected ? WovenPalette.muted.opacity(0.55) : .clear,
                    in: RoundedRectangle(cornerRadius: 8, style: .continuous)
                )
            }
        }
    }

    private func optionLabel(_ option: String) -> String {
        if showsDescriptions {
            return optionMetadata[option]?.name ?? option
        }
        if capitalizeOptions {
            return optionMetadata[option]?.name ?? sessionThinkingLabel(option)
        }
        return SessionOptionMetadata.modelLabel(id: option, metadata: optionMetadata[option])
    }

    private func needsDisambiguation(_ option: String) -> Bool {
        options.contains { $0 != option && optionLabel($0) == optionLabel(option) }
    }

    private func disambiguationLabel(_ option: String) -> String {
        if isModelMenu, let description = optionDescription(option),
           !options.contains(where: {
               $0 != option && optionLabel($0) == optionLabel(option)
                   && optionDescription($0) == description
           }) {
            return description
        }
        return option
    }

    private func optionDescription(_ option: String) -> String? {
        guard let description = optionMetadata[option]?.description,
              !description.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return description
    }

    private func optionHelp(_ option: String) -> String {
        [optionLabel(option), optionLabel(option) == option ? nil : option,
         optionDescription(option)].compactMap { $0 }.joined(separator: "\n")
    }

    private func rowHeight(_ option: String) -> CGFloat {
        let base: CGFloat = needsDisambiguation(option) ? 52 : 38
        return base + (showsDescriptions && optionDescription(option) != nil ? 48 : 0)
    }
}

/// A model menu's harnesses: each one's logo and name, its state under a
/// harness that is not ready, dimmed when it cannot be chosen.
struct ComposerHarnessRow: View {
    let harnesses: [ComposerHarness]
    let onSelect: (ComposerHarness) -> Void

    var body: some View {
        HStack(spacing: 2) {
            ForEach(harnesses) { harness in
                ComposerPopoverRow(action: { onSelect(harness) }) {
                    VStack(spacing: 3) {
                        HarnessLogoIcon(logo: HarnessLogo(runtimeKind: harness.runtimeKind), size: 18)
                            .frame(height: 20)
                        Text(harness.runtimeKind.displayName)
                            .font(.system(size: 10.5, weight: harness.state == .selected ? .semibold : .regular))
                            .lineLimit(1)
                            .minimumScaleFactor(0.85)
                        if case .unavailable(let reason) = harness.state {
                            Text(reason)
                                .font(.system(size: 9.5))
                                .foregroundStyle(WovenPalette.mutedForeground)
                                .lineLimit(1)
                        }
                    }
                    .foregroundStyle(WovenPalette.foreground)
                    .opacity(opacity(harness.state))
                    .frame(maxWidth: .infinity, minHeight: 52)
                    .padding(.horizontal, 2)
                    .background(
                        harness.state == .selected ? WovenPalette.muted.opacity(0.55) : .clear,
                        in: RoundedRectangle(cornerRadius: 8, style: .continuous)
                    )
                }
                .help(harness.state.isUnavailable ? help(harness) : "")
                .accessibilityLabel(help(harness))
                .accessibilityValue(harness.state == .selected ? "Selected" : "")
            }
        }
    }

    private func opacity(_ state: ComposerHarness.State) -> Double {
        switch state {
        case .selected, .available: 1
        case .unavailable: 0.5
        }
    }

    private func help(_ harness: ComposerHarness) -> String {
        switch harness.state {
        case .unavailable(let reason): "\(harness.runtimeKind.displayName): \(reason). Open its settings."
        default: harness.runtimeKind.displayName
        }
    }
}

struct ComposerPopoverRow<Content: View>: View {
    @Environment(\.wovenTheme) private var theme
    let action: () -> Void
    let content: Content
    @State private var hovered = false

    init(action: @escaping () -> Void, @ViewBuilder content: () -> Content) {
        self.action = action
        self.content = content()
    }

    var body: some View {
        Button(action: action) {
            content
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .background(
            hovered ? theme.palette.themeWhisper : .clear,
            in: RoundedRectangle(cornerRadius: 10, style: .continuous)
        )
        .onHover { hovered = $0 }
    }
}

struct ComposerPopoverModifier: ViewModifier {
    @Environment(\.wovenTheme) private var theme

    func body(content: Content) -> some View {
        content
            .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            .background(
                theme.palette.surface.opacity(0.72),
                in: RoundedRectangle(cornerRadius: 16, style: .continuous)
            )
            .overlay {
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .stroke(theme.palette.border.opacity(0.45), lineWidth: 1)
            }
            .shadow(color: WovenPalette.foreground.opacity(0.12), radius: 24, y: 14)
    }
}

extension View {
    func composerPopover() -> some View {
        modifier(ComposerPopoverModifier())
    }
}

func sessionThinkingLabel(_ value: String) -> String {
    value.replacingOccurrences(of: "_", with: " ").capitalized
}

/// A device the composer offers a new chat: one its project has a folder on.
struct ComposerDevice: Identifiable, Hashable {
    let id: String
    let name: String
    /// Online.
    let available: Bool
}
