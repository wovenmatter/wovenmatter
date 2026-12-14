import AppKit
import SwiftUI

struct ConversationEmptyState: View {
    let icon: LucideGlyph
    /// Shown in place of `icon` for a harness's chat.
    var harnessLogo: HarnessLogo? = nil
    let title: String
    var detail: String? = nil

    var body: some View {
        VStack(spacing: 0) {
            if let harnessLogo {
                HarnessLogoIcon(logo: harnessLogo, size: 48)
                    .frame(width: 56, height: 56)
            } else {
                ZStack {
                    Circle()
                        .fill(WovenPalette.primaryFill)
                        .frame(width: 56, height: 56)
                        .shadow(color: WovenPalette.primaryFill.opacity(0.30), radius: 15, y: 8)
                    LucideIcon(glyph: icon, size: 22)
                        .foregroundStyle(WovenPalette.primaryForeground)
                }
            }
            Text(title)
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(WovenPalette.foreground)
                .multilineTextAlignment(.center)
                .padding(.top, 16)
            if let detail {
                Text(detail)
                    .font(.system(size: 12.5))
                    .foregroundStyle(WovenPalette.mutedForeground)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 430)
                    .padding(.top, 4)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 80)
    }
}

struct InlineError: View {
    @Environment(\.wovenTheme) private var theme
    let text: String

    var body: some View {
        HStack(spacing: 9) {
            LucideIcon(glyph: .alertCircle, size: 15)
            Text(text).lineLimit(3)
            Spacer()
        }
        .font(.system(size: 12))
        .foregroundStyle(WovenPalette.danger)
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(WovenPalette.danger.opacity(0.07))
        // Shown above the composer too, where the chat scrolls beneath it.
        .background(theme.palette.surface)
        .clipShape(RoundedRectangle(cornerRadius: WovenMetrics.controlRadius, style: .continuous))
    }
}

struct RevealRailButton: View {
    enum Side { case left, right }
    let side: Side
    var width: CGFloat = 36
    var height: CGFloat = 36
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            LucideIcon(
                glyph: side == .left ? .rightCollapse : .leftCollapse,
                size: 18
            )
            .frame(width: width, height: height)
        }
        .buttonStyle(WovenIconButtonStyle())
        .help("Show sidebar")
    }
}

/// Observe clicks in this form's native window without consuming control events.
/// Native text fields do not reliably deliver their surrounding SwiftUI tap gesture.
private struct FormFocusDismissalMonitor: NSViewRepresentable {
    let onDismiss: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSView {
        let view = NSView(frame: .zero)
        context.coordinator.update(view: view, onDismiss: onDismiss)
        return view
    }

    func updateNSView(_ view: NSView, context: Context) {
        context.coordinator.update(view: view, onDismiss: onDismiss)
    }

    static func dismantleNSView(_ view: NSView, coordinator: Coordinator) {
        coordinator.stop()
    }

    @MainActor
    final class Coordinator {
        private weak var view: NSView?
        private var eventMonitor: Any?
        private var onDismiss: () -> Void = {}

        func update(view: NSView, onDismiss: @escaping () -> Void) {
            self.view = view
            self.onDismiss = onDismiss
            guard eventMonitor == nil else { return }
            eventMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) {
                [weak self] event in
                guard let self, let view = self.view, let window = view.window else { return event }
                guard event.window === window,
                      let editor = window.firstResponder as? NSTextView, editor.isFieldEditor else { return event }
                let field = (editor.delegate as? NSView) ?? editor
                let fieldPoint = field.convert(event.locationInWindow, from: nil)
                guard !field.bounds.contains(fieldPoint) else { return event }
                self.onDismiss()
                window.endEditing(for: nil)
                window.makeFirstResponder(nil)
                return event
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

private struct QuietTextInputModifier: ViewModifier {
    @Environment(\.wovenTheme) private var theme
    let font: Font

    func body(content: Content) -> some View {
        content
            .textFieldStyle(.plain)
            .font(font)
            .foregroundStyle(WovenPalette.foreground)
            .focusEffectDisabled()
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .background(theme.palette.input, in: RoundedRectangle(cornerRadius: WovenMetrics.controlRadius))
            .overlay {
                RoundedRectangle(cornerRadius: WovenMetrics.controlRadius)
                    .stroke(theme.palette.border, lineWidth: 1)
                    .allowsHitTesting(false)
            }
    }
}

extension View {
    func formFocusDismissal(_ onDismiss: @escaping () -> Void) -> some View {
        background {
            FormFocusDismissalMonitor(onDismiss: onDismiss)
                .allowsHitTesting(false)
        }
    }

    func quietTextInput(font: Font = .system(size: 13)) -> some View {
        modifier(QuietTextInputModifier(font: font))
    }
}

struct ProjectNamePopover: View {
    let title: String
    var placeholder = "Project name"
    let actionTitle: String
    @Binding var name: String
    /// An empty name may be committed, to go back to a default.
    var allowsEmpty = false
    let onCancel: () -> Void
    let onCommit: () -> Void
    @FocusState private var nameFocused: Bool

    private var canCommit: Bool {
        allowsEmpty || !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(title)
                .font(.system(size: 14, weight: .semibold))
            TextField(placeholder, text: $name)
                .focused($nameFocused)
                .quietTextInput()
                .onSubmit {
                    if canCommit { onCommit() }
                }
            HStack {
                Spacer()
                Button("Cancel", action: onCancel)
                    .keyboardShortcut(.cancelAction)
                Button(actionTitle, action: onCommit)
                    .keyboardShortcut(.defaultAction)
                    .disabled(!canCommit)
            }
        }
        .padding(16)
        .frame(width: 280)
        .formFocusDismissal { nameFocused = false }
        .task { nameFocused = true }
    }
}

struct RailRow: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.workspaceApplicationModel) private var appModel
    @State private var hovered = false
    @State private var detailsHoverTask: Task<Void, Never>?
    @State private var readAheadTask: Task<Void, Never>?
    let icon: LucideGlyph
    var harnessLogo: HarnessLogo? = nil
    let title: String
    let hoverID: String
    var trailing: String? = nil
    var showsPin = false
    var selected = false
    var isRunningConversation = false
    var conversationID: String? = nil
    /// A reply the person has not seen: the dot chat rows show.
    var isUnread = false
    var iconColor: Color? = nil
    var pinMenuTitle: String? = nil
    var onTogglePin: (() -> Void)? = nil
    var moveUpTitle: String? = nil
    var moveUpEnabled = true
    var onMoveUp: (() -> Void)? = nil
    var moveDownTitle: String? = nil
    var moveDownEnabled = true
    var onMoveDown: (() -> Void)? = nil
    var renameMenuTitle: String? = nil
    var onRename: (() -> Void)? = nil
    var exportMenuTitle: String? = nil
    var onExport: (() -> Void)? = nil
    var referenceMenuTitle: String? = nil
    var onManageReferences: (() -> Void)? = nil
    var destructiveMenuTitle: String? = nil
    var onDelete: (() -> Void)? = nil
    /// The pop-out the row shows after the pointer rests on it.
    var details: RailRowDetails? = nil
    /// The row whose pop-out shows, by its details' id; one at a time.
    var presentedDetailsID: Binding<String?> = .constant(nil)
    /// The row is pressed (true), before it is let go and acts, or let go (false).
    var onPress: ((Bool) -> Void)? = nil
    let action: () -> Void

    private var hasContextMenu: Bool {
        onTogglePin != nil || onMoveUp != nil || onMoveDown != nil
            || onRename != nil || onExport != nil || onManageReferences != nil || onDelete != nil
    }

    var body: some View {
        let activityPresentation = ConversationActivityPresentation.resolve(
            isRunning: isRunningConversation,
            reduceMotion: reduceMotion
        )
        Button {
            dismissDetails()
            action()
        } label: {
            HStack(spacing: 8) {
                Group {
                    if let harnessLogo {
                        HarnessLogoIcon(logo: harnessLogo, size: 15)
                    } else {
                        LucideIcon(glyph: icon, size: 13)
                            .foregroundStyle(iconColor ?? WovenPalette.foreground)
                    }
                }
                .frame(width: 15, height: 15)
                Text(title)
                    .lineLimit(1)
                Spacer(minLength: 4)
                if let conversationID { WorkspaceSessionIndicators(sessionID: conversationID) }
                if isUnread { UnreadDot() }
                if showsPin {
                    LucideIcon(glyph: .pin, size: 11)
                        .foregroundStyle(WovenPalette.foreground)
                        .accessibilityLabel("Pinned")
                }
                if let trailing {
                    Text(trailing)
                        .font(.system(size: 10))
                        .monospacedDigit()
                        .foregroundStyle(WovenPalette.foreground)
                }
            }
            .font(.system(size: 13, weight: selected ? .medium : .regular))
            .foregroundStyle(WovenPalette.foreground)
            .padding(.horizontal, 12)
            .frame(height: WovenMetrics.rowHeight)
            .background {
                ActiveConversationRowBackground(
                    presentation: activityPresentation,
                    selected: selected,
                    hovered: hovered,
                    cornerRadius: 8
                )
            }
            .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
        .buttonStyle(RailButtonStyle(onPress: onPress))
        .scrollAwareHover($hovered, token: hoverID)
        .accessibilityValue(details?.accessibilityValue ?? "")
        .onChange(of: hovered) { _, isHovered in
            readAheadTask?.cancel()
            readAheadTask = nil
            if isHovered, let conversationID {
                // So the chat shows the moment it is chosen.
                readAheadTask = Task { @MainActor in await appModel?.sessions.readAheadAfterHover(conversationID) }
            }
            detailsHoverTask?.cancel()
            if isHovered, let details {
                detailsHoverTask = Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(440))
                    guard !Task.isCancelled, hovered, NSEvent.pressedMouseButtons == 0 else { return }
                    presentedDetailsID.wrappedValue = details.id
                }
            } else {
                dismissDetails()
            }
        }
        .background {
            if let details {
                ConversationPopover(isPresented: Binding(
                    get: { presentedDetailsID.wrappedValue == details.id },
                    set: { if !$0 { dismissDetails() } }
                )) {
                    switch details {
                    case .project(let project): ProjectHoverCard(details: project)
                    case .conversation(let presentation): ConversationHoverCard(presentation: presentation)
                    case .document(let document): DocumentHoverCard(details: document)
                    }
                }
            }
        }
        .onDisappear {
            readAheadTask?.cancel()
            dismissDetails()
        }
        .onReceive(NotificationCenter.default.publisher(for: .sidebarDragBegan)) { _ in dismissDetails() }
        .contextMenu {
            if hasContextMenu {
                if let pinMenuTitle, let onTogglePin {
                    Button(pinMenuTitle, action: onTogglePin)
                }
                if let moveUpTitle, let onMoveUp {
                    Button(action: onMoveUp) {
                        Label {
                            Text(moveUpTitle)
                        } icon: {
                            LucideIcon(glyph: .arrowUp, size: 12)
                        }
                    }
                    .disabled(!moveUpEnabled)
                }
                if let moveDownTitle, let onMoveDown {
                    Button(action: onMoveDown) {
                        Label {
                            Text(moveDownTitle)
                        } icon: {
                            LucideIcon(glyph: .arrowDown, size: 12)
                        }
                    }
                    .disabled(!moveDownEnabled)
                }
                if let renameMenuTitle, let onRename {
                    Button(renameMenuTitle, action: onRename)
                }
                if let referenceMenuTitle, let onManageReferences {
                    Button(referenceMenuTitle, action: onManageReferences)
                }
                if let exportMenuTitle, let onExport {
                    Divider()
                    Button(exportMenuTitle, action: onExport)
                }
                if let destructiveMenuTitle, let onDelete {
                    Divider()
                    Button(destructiveMenuTitle, role: .destructive, action: onDelete)
                }
            }
        }
    }
    private func dismissDetails() {
        detailsHoverTask?.cancel()
        detailsHoverTask = nil
        if let details, presentedDetailsID.wrappedValue == details.id {
            presentedDetailsID.wrappedValue = nil
        }
    }
}

/// What a rail row's hover pop-out shows: a project, or a chat, note or app as their rows show it.
enum RailRowDetails {
    case project(ProjectHoverDetails)
    case conversation(ConversationRowPresentation)
    case document(DocumentHoverDetails)

    var id: String {
        switch self {
        case .project(let details): "project:\(details.id)"
        case .conversation(let presentation): "conversation:\(presentation.id)"
        case .document(let details): "document:\(details.id)"
        }
    }

    var accessibilityValue: String {
        switch self {
        case .project(let details): details.accessibilityValue
        case .conversation: ""
        case .document(let details): details.accessibilityValue
        }
    }
}

struct DisclosureHeading: View {
    let title: String
    let expanded: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Text(title)
                Spacer()
                LucideIcon(glyph: .chevronDown, size: 12)
                    .rotationEffect(.degrees(expanded ? 0 : -90))
            }
            .font(.system(size: 10, weight: .semibold))
            .foregroundStyle(WovenPalette.foreground)
            .padding(.horizontal, 12)
            .frame(height: 26)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

/// The line under a list's pinned rows.
struct PinnedSeparator: View {
    @Environment(\.wovenTheme) private var theme

    var body: some View {
        Rectangle()
            .fill(theme.palette.border)
            .frame(height: 1)
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
    }
}

struct EmptyListRow: View {
    let text: String

    var body: some View {
        Text(text)
            .font(.system(size: 12))
            .foregroundStyle(WovenPalette.foreground)
            .padding(.horizontal, 12)
            .frame(minHeight: WovenMetrics.rowHeight)
    }
}

struct ConversationRow: View {
    @Environment(\.workspaceApplicationModel) private var appModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hovered = false
    @State private var overDisclosure = false
    @State private var hoverCardTask: Task<Void, Never>?
    let presentation: ConversationRowPresentation
    let selected: Bool
    let isRunning: Bool
    @Binding var detailCardState: ConversationDetailCardState
    let onConversationAction: (WorkspaceConversationRecord, ConversationMenuAction) -> Void
    /// Settle or Un-settle on hover in the Inbox.
    var inboxAction: InboxRowAction? = nil
    /// The chat's pin in the Inbox, in the Inbox.
    var inboxPin: RowPin? = nil
    var pinnedNeighbors: PinnedNeighbors? = nil
    var guide: [Bool] = []
    var disclosure: SubagentDisclosure? = nil
    /// The row is pressed (true): the chat is made ready while it is held; or let go (false).
    let onPress: (Bool) -> Void
    let action: () -> Void

    var body: some View {
        let conversation = presentation.conversation
        let hoverAction = hovered ? inboxAction : nil
        let runningChildren = disclosure == nil ? 0 : appModel?.workspace.subagentsBelow(presentation.id)
            .count(where: { $0.activity == .working }) ?? 0
        let fold = disclosure.map { SubagentFold(count: runningChildren, expanded: $0.expanded) }
        let activityPresentation = ConversationActivityPresentation.resolve(
            isRunning: isRunning,
            reduceMotion: reduceMotion
        )
        let meta = presentation.meta
        let accessibility = ConversationRowAccessibility.resolve(
            conversation: conversation,
            title: presentation.title,
            meta: meta,
            preview: presentation.preview,
            time: presentation.time
        )

        Button {
            // Opening a chat must not present or pin its hover preview. A fresh
            // hover entry is required before the usual delay can start again.
            hoverCardTask?.cancel()
            hoverCardTask = nil
            detailCardState.completePrimaryAction()
            action()
        } label: {
            if guide.isEmpty {
                ConversationRowLabel(
                    title: presentation.title,
                    project: meta.projectLabel,
                    device: meta.locationLabel,
                    harness: meta.agentLabel,
                    time: presentation.time,
                    glyph: agentGlyph,
                    harnessLogo: harnessLogo,
                    sessionID: conversation.id,
                    unread: conversation.unread,
                    selected: selected,
                    hovered: hovered,
                    activity: activityPresentation,
                    hoverAction: hoverAction,
                    fold: fold,
                    isSubagent: conversation.parentID != nil
                )
            } else {
                SubagentRowLabel(guide: guide, title: presentation.title, logo: harnessLogo,
                                 status: childStatus, unread: conversation.unread,
                                 selected: selected, hovered: hovered, activity: activityPresentation,
                                 fold: fold)
            }
        }
        .buttonStyle(RailButtonStyle(onPress: onPress))
        .overlay(alignment: .bottomTrailing) {
            if let disclosure, let fold {
                // Over the space the label keeps for it, left of the harness
                // logo or status, which stay at the far right.
                Button(action: disclosure.toggle) {
                    fold.contentShape(Rectangle())
                }
                .buttonStyle(WovenIconButtonStyle())
                .onHover { overDisclosure = $0 }
                .onDisappear { overDisclosure = false }
                .padding(.trailing, SubagentFold.trailingInset)
                .padding(.bottom, guide.isEmpty ? 5 : 3)
            }
        }
        .overlay(alignment: .topTrailing) {
            if let hoverAction { InboxRowActionButton(rowAction: hoverAction) }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibility.label)
        .accessibilityValue(accessibilityValue(accessibility.value, runningChildren: runningChildren))
        .accessibilityHint(accessibility.hint)
        .accessibilityActions {
            if let inboxAction { Button(inboxAction.title, action: inboxAction.action) }
            if let disclosure {
                Button(disclosure.expanded ? "Hide subagents" : "Show subagents", action: disclosure.toggle)
            }
        }
        .scrollAwareHover($hovered, token: "conversation:\(conversation.id)")
        .onChange(of: hovered && !overDisclosure) { _, isHovered in
            hoverCardTask?.cancel()
            hoverCardTask = nil
            if isHovered {
                hoverCardTask = Task { @MainActor in
                    // So the chat shows the moment it is chosen.
                    await appModel?.sessions.readAheadAfterHover(conversation.id)
                    try? await Task.sleep(for: .milliseconds(440))
                    guard !Task.isCancelled, hovered, !overDisclosure, !Self.isMouseButtonPressed else { return }
                    detailCardState.setHovered(true, conversationID: conversation.id)
                }
            } else {
                detailCardState.setHovered(false, conversationID: conversation.id)
            }
        }
        .background {
            ConversationPopover(isPresented: detailCardPresented) {
                ConversationHoverCard(presentation: presentation)
            }
        }
        .modifier(ConversationContextMenu(
            conversation: conversation,
            isRunning: isRunning,
            inboxAction: inboxAction,
            inboxPin: inboxPin,
            pinnedNeighbors: pinnedNeighbors,
            onAction: onConversationAction
        ))
        .onDisappear {
            hoverCardTask?.cancel()
            detailCardState.remove(conversationID: conversation.id)
        }
        .onReceive(NotificationCenter.default.publisher(for: .sidebarDragBegan)) { _ in
            hoverCardTask?.cancel()
            hoverCardTask = nil
            if detailCardState.presentedConversationID == conversation.id { detailCardState.dismiss() }
        }
    }

    private func accessibilityValue(_ base: String, runningChildren: Int) -> String {
        var value = base
        if let childStatus { value += ", " + childStatus.label }
        if disclosure != nil { value += ", \(runningChildren) subagents running" }
        let id = presentation.conversation.id
        if appModel?.agentTools.timers.contains(where: { $0.sessionID == id && !$0.isPaused }) == true {
            value += ", active timer"
        }
        return value
    }

    private var childStatus: SubagentStatus? {
        guard !guide.isEmpty else { return nil }
        let chat = presentation.conversation
        return SubagentStatus(chat, reachable: (try? appModel?.workspace.server(for: chat.machineID)) != nil)
    }

    private var agentGlyph: LucideGlyph {
        if let agent = presentation.agent {
            return agentIconGlyph(agent)
        }
        return presentation.conversation.runtimeKind == nil ? .bot : .terminal
    }

    private static var isMouseButtonPressed: Bool {
        NSEvent.pressedMouseButtons != 0
    }

    private var harnessLogo: HarnessLogo? {
        if let agent = presentation.agent {
            return HarnessLogo(runtimeKind: agent.runtimeKind)
        }
        return presentation.conversation.runtimeKind.map {
            HarnessLogo(runtimeKind: $0)
        }
    }

    private var detailCardPresented: Binding<Bool> {
        Binding(
            get: {
                detailCardState.presentedConversationID == presentation.id
            },
            set: { presented in
                if !presented, detailCardState.presentedConversationID == presentation.id {
                    detailCardState.dismiss()
                }
            }
        )
    }
}

/// The dot a row shows for a reply the person has not seen.
struct UnreadDot: View {
    var body: some View {
        Circle()
            .fill(WovenPalette.foreground)
            .frame(width: 6, height: 6)
            .accessibilityLabel("Unread")
    }
}

/// The same three lines in a project and the Inbox. Only the top line
/// changes on hover, so the title always has the full width.
struct ConversationRowLabel: View {
    let title: String
    let project: String
    let device: String
    let harness: String
    let time: String
    let glyph: LucideGlyph
    var harnessLogo: HarnessLogo? = nil
    var sessionID: String? = nil
    let unread: Bool
    let selected: Bool
    let hovered: Bool
    let activity: ConversationActivityPresentation
    var hoverAction: InboxRowAction? = nil
    /// Its subagents' count and chevron, which the row overlays here.
    var fold: SubagentFold? = nil
    var isSubagent = false

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 5) {
                LucideIcon(glyph: sessionID == nil ? glyph : (isSubagent ? .gitBranch : .folder), size: 12)
                Text(project)
                if let sessionID { WorkspacePullRequestBadge(sessionID: sessionID).layoutPriority(1) }
                Spacer(minLength: 0)
                if unread { UnreadDot() }
                if let hoverAction {
                    // Reserve the overlaid button's width without changing the row height.
                    hoverAction.label.hidden().frame(height: 0)
                } else {
                    Text(time).monospacedDigit().fixedSize()
                }
            }
            Text(title)
                .font(.system(size: 14, weight: selected ? .semibold : .medium))
                .foregroundStyle(WovenPalette.foreground)
                .frame(maxWidth: .infinity, alignment: .leading)
            HStack(spacing: 5) {
                LucideIcon(glyph: .monitor, size: 12)
                Text(device)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if let sessionID {
                    WorkspaceSessionIndicators(sessionID: sessionID, showsLink: false, showsWorking: fold == nil)
                }
                if let fold { fold.placeholder }
                Group {
                    if let harnessLogo {
                        HarnessLogoIcon(logo: harnessLogo, size: 14)
                    } else {
                        LucideIcon(glyph: glyph, size: 14)
                    }
                }
                .frame(width: SubagentFold.endWidth)
                .help(harness)
            }
        }
        .lineLimit(1)
        .font(.system(size: 11.5))
        .foregroundStyle(WovenPalette.foreground.opacity(0.74))
        .conversationRowFrame(selected: selected, hovered: hovered, activity: activity)
    }
}

extension View {
    /// Shared padding and background for chat rows and the two-line bot list.
    func conversationRowFrame(selected: Bool, hovered: Bool, activity: ConversationActivityPresentation) -> some View {
        padding(.horizontal, 12)
            .padding(.vertical, 9)
            .frame(maxWidth: .infinity, alignment: .leading)
            .frame(minHeight: 54)
            .background {
                ActiveConversationRowBackground(
                    presentation: activity,
                    selected: selected,
                    hovered: hovered,
                    cornerRadius: WovenMetrics.controlRadius
                )
            }
            .contentShape(RoundedRectangle(cornerRadius: WovenMetrics.controlRadius, style: .continuous))
    }
}

/// A bot's main channel or own thread, the Forum or a Forum thread, listed like a chat.
struct BotChatRow: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hovered = false
    let chat: BotChatSummary
    let device: String
    let selected: Bool
    let isRunning: Bool
    /// Settle or Un-settle on hover in the Inbox.
    var inboxAction: InboxRowAction? = nil
    /// Its pin in the Inbox.
    let inboxPin: RowPin
    let action: () -> Void

    var body: some View {
        let (subtitle, glyph, untitled): (String, LucideGlyph, String) = switch chat.kind {
        case .main: ("Main channel", .bot, "Bot")
        case .thread: (chat.botName ?? "Bot", .messageSquare, "Untitled thread")
        case .forum: ("Bots", .messageSquareReply, "Forum")
        case .forumThread: ("Forum", .messageSquare, "Untitled thread")
        }
        let title = listPreview(chat.title.isEmpty ? untitled : chat.title, limit: 160)
        let time = shortTime(chat.lastActivityAt)
        let hoverAction = hovered ? inboxAction : nil
        Button(action: action) {
            ConversationRowLabel(
                title: title,
                project: subtitle,
                device: device,
                harness: "Bots",
                time: time,
                glyph: glyph,
                unread: chat.unread,
                selected: selected,
                hovered: hovered,
                activity: ConversationActivityPresentation.resolve(isRunning: isRunning, reduceMotion: reduceMotion),
                hoverAction: hoverAction
            )
        }
        .buttonStyle(RailButtonStyle())
        .overlay(alignment: .topTrailing) {
            if let hoverAction { InboxRowActionButton(rowAction: hoverAction) }
        }
        .contextMenu {
            if let inboxAction { Button(inboxAction.title, action: inboxAction.action) }
            PinMenuButtons(isPinned: inboxPin.isPinned, neighbors: inboxPin.neighbors,
                           onSetPinned: inboxPin.setPinned, onMove: inboxPin.move)
        }
        .id(RowMenuIdentity(id: chat.id, title: title, isPinned: inboxPin.isPinned, actionsRestricted: false,
                            settles: inboxAction?.title, pinnedNeighbors: inboxPin.neighbors))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(title)
        .accessibilityValue(([chat.unread ? "Unread" : nil, subtitle, device, time,
                              chat.preview.map { "Last message \($0)" }]
            .compactMap { $0 }).joined(separator: ". "))
        .accessibilityHint("Press to open the chat.")
        .accessibilityActions { if let inboxAction { Button(inboxAction.title, action: inboxAction.action) } }
        .scrollAwareHover($hovered, token: "bot-chat:\(chat.sessionID)")
    }
}

/// What an Inbox row's hover button does: Settle, which takes it out of the list
/// until something new comes, or Un-settle, which brings it back.
struct InboxRowAction {
    let title: String
    let glyph: LucideGlyph
    let action: () -> Void

    @MainActor var label: some View {
        HStack(spacing: 4) {
            LucideIcon(glyph: glyph, size: 12)
            Text(title)
                .font(.system(size: 11, weight: .medium))
        }
        .foregroundStyle(WovenPalette.foreground)
        .padding(.horizontal, 6)
        .fixedSize()
    }

    static func settle(_ action: @escaping () -> Void) -> Self { Self(title: "Settle", glyph: .check, action: action) }
    static func unsettle(_ action: @escaping () -> Void) -> Self { Self(title: "Un-settle", glyph: .rotate, action: action) }
}

/// An Inbox row's hover button takes the time's place.
struct InboxRowActionButton: View {
    @Environment(\.wovenTheme) private var theme
    @State private var hovered = false
    let rowAction: InboxRowAction

    var body: some View {
        Button(action: rowAction.action) {
            rowAction.label
                .frame(height: 22)
                .background(hovered ? theme.palette.themeSoft : theme.palette.themeWhisper,
                            in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
        .help(rowAction.title)
        .padding(.top, 5)
        .padding(.trailing, 6)
    }
}

/// Hover pop-out for a chat row.
struct ConversationHoverCard: View {
    @Environment(\.workspaceApplicationModel) private var model
    let presentation: ConversationRowPresentation

    var body: some View {
        let meta = presentation.meta
        VStack(alignment: .leading, spacing: 10) {
            Text(presentation.conversation.title.isEmpty ? presentation.title : presentation.conversation.title)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(WovenPalette.foreground)
                .fixedSize(horizontal: false, vertical: true)

            VStack(alignment: .leading, spacing: 7) {
                HoverCardRow(icon: .folder, text: meta.projectLabel)
                if let agent = presentation.agent, agent.runtimeKind == .opencode {
                    HoverCardRow(icon: .bot, text: agentDisplayName(agent))
                }
                if let runtime = meta.runtimeLabel {
                    HoverCardRow(
                        icon: .terminal,
                        harnessLogo: meta.runtimeKind.map {
                            HarnessLogo(runtimeKind: $0)
                        },
                        text: runtime
                    )
                }
                HoverCardRow(icon: meta.locationKind.glyph, text: meta.locationLabel)
                if let managerID = presentation.conversation.managerID {
                    let workspace = model?.workspace
                    let manager = workspace?.conversation(id: managerID) ?? workspace?.botChat(id: managerID)
                    let name = manager.flatMap { $0.title.isEmpty ? nil : $0.title } ?? "another chat"
                    HoverCardRow(icon: .gitBranch, text: presentation.conversation.parentID == nil
                        ? "Managed by \(name)" : "Subagent of \(name)")
                }
                if presentation.conversation.isScheduledTask {
                    Text("Scheduled task")
                        .font(.system(size: 12))
                        .foregroundStyle(WovenPalette.mutedForeground)
                }
            }

            WorkspaceSessionProvenance(sessionID: presentation.id)

            if presentation.conversation.lastMessagePreview != nil, !presentation.preview.isEmpty {
                Divider().opacity(0.35)
                Text(presentation.preview)
                    .font(.system(size: 11.5))
                    .foregroundStyle(WovenPalette.mutedForeground)
                    .lineLimit(3)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Text(presentation.time)
                .font(.system(size: 10.5))
                .foregroundStyle(WovenPalette.mutedForeground.opacity(0.9))
        }
        .padding(14)
        .frame(width: 260, alignment: .leading)
    }
}

/// One line of a hover card: an icon, or a harness's logo, then its text.
struct HoverCardRow: View {
    let icon: LucideGlyph
    var harnessLogo: HarnessLogo? = nil
    let text: String

    var body: some View {
        HStack(spacing: 8) {
            Group {
                if let harnessLogo {
                    HarnessLogoIcon(logo: harnessLogo, size: 14)
                } else {
                    LucideIcon(glyph: icon, size: 13)
                        .foregroundStyle(WovenPalette.mutedForeground)
                }
            }
            .frame(width: 14, height: 14)
            Text(text)
                .font(.system(size: 12.5))
                .foregroundStyle(WovenPalette.foreground.opacity(0.92))
                .lineLimit(2)
            Spacer(minLength: 0)
        }
    }
}

/// What a note's or app's hover card shows, as a chat's does: its title, project,
/// the start of its text and when it last changed.
struct DocumentHoverDetails: Equatable {
    let id: String
    let title: String
    let projectLabel: String
    let preview: String
    let time: String

    init(document: WorkspaceNoteRecord, projects: [ProjectRecord]) {
        id = document.id
        title = listPreview(document.displayTitle, limit: 160)
        if let projectID = document.projectID, let project = projects.first(where: { $0.id == projectID }) {
            let name = project.name.trimmingCharacters(in: .whitespacesAndNewlines)
            projectLabel = name.isEmpty ? "Untitled project" : name
        } else {
            projectLabel = "All projects"
        }
        preview = document.kind == .note ? listPreview(document.preview, limit: 180) : ""
        time = shortTime(document.updatedAt ?? document.createdAt)
    }

    var accessibilityValue: String {
        "Project \(projectLabel)"
    }
}

struct DocumentHoverCard: View {
    let details: DocumentHoverDetails

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(details.title)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(WovenPalette.foreground)
                .lineLimit(3)
                .fixedSize(horizontal: false, vertical: true)

            HoverCardRow(icon: .folder, text: details.projectLabel)

            if !details.preview.isEmpty {
                Divider().opacity(0.35)
                Text(details.preview)
                    .font(.system(size: 11.5))
                    .foregroundStyle(WovenPalette.mutedForeground)
                    .lineLimit(3)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if !details.time.isEmpty {
                Text(details.time)
                    .font(.system(size: 10.5))
                    .foregroundStyle(WovenPalette.mutedForeground.opacity(0.9))
            }
        }
        .padding(14)
        .frame(width: 260, alignment: .leading)
    }
}

struct NoteRow: View {
    @Environment(\.wovenTheme) private var theme
    @State private var hovered = false
    @State private var detailsHoverTask: Task<Void, Never>?
    let presentation: NoteRowPresentation
    /// The pop-out the row shows after the pointer rests on it.
    let details: DocumentHoverDetails
    /// The row whose pop-out shows, by its note's id; one at a time.
    @Binding var presentedDetailsID: String?
    let selected: Bool
    /// The projects Move to project offers.
    var projectChoices: [ProjectRecord] = []
    var projectID: String? = nil
    var onMoveToProject: ((String?) -> Void)? = nil
    var pinnedNeighbors: PinnedNeighbors? = nil
    let onNoteAction: (WorkspaceNoteRecord, NoteMenuAction) -> Void
    let action: () -> Void

    var body: some View {
        let note = presentation.note

        Button {
            dismissDetails()
            action()
        } label: {
            HStack(spacing: 10) {
                Group {
                    switch presentation.kind {
                    case .note:
                        LucideIcon(glyph: .fileText, size: 18)
                    case .html:
                        Image(systemName: "chevron.left.forwardslash.chevron.right")
                            .font(.system(size: 14, weight: .medium))
                    }
                }
                .foregroundStyle(WovenPalette.foreground)
                .frame(width: 18)
                VStack(alignment: .leading, spacing: 2) {
                    Text(presentation.title)
                        .font(.system(size: 13, weight: selected ? .semibold : .medium))
                        .lineLimit(1)
                    Text(presentation.preview)
                        .font(.system(size: 11))
                        .foregroundStyle(WovenPalette.foreground)
                        .lineLimit(1)
                }
                Spacer()
            }
            .padding(.horizontal, 12)
            .frame(height: 54)
            .background(
                selected ? theme.palette.themeStrong : hovered ? theme.palette.themeWhisper : .clear,
                in: RoundedRectangle(cornerRadius: WovenMetrics.controlRadius, style: .continuous)
            )
            .contentShape(RoundedRectangle(cornerRadius: WovenMetrics.controlRadius, style: .continuous))
        }
        .buttonStyle(RailButtonStyle())
        .scrollAwareHover($hovered, token: "note:\(note.id)")
        .accessibilityValue(details.accessibilityValue)
        .onChange(of: hovered) { _, isHovered in
            detailsHoverTask?.cancel()
            if isHovered {
                detailsHoverTask = Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(440))
                    guard !Task.isCancelled, hovered, NSEvent.pressedMouseButtons == 0 else { return }
                    presentedDetailsID = details.id
                }
            } else {
                dismissDetails()
            }
        }
        .background {
            ConversationPopover(isPresented: Binding(
                get: { presentedDetailsID == details.id },
                set: { if !$0 { dismissDetails() } }
            )) {
                DocumentHoverCard(details: details)
            }
        }
        .onDisappear { dismissDetails() }
        .modifier(NoteContextMenu(note: note, projectChoices: projectChoices, projectID: projectID,
                                  onMoveToProject: onMoveToProject, pinnedNeighbors: pinnedNeighbors,
                                  onAction: onNoteAction))
    }

    private func dismissDetails() {
        detailsHoverTask?.cancel()
        detailsHoverTask = nil
        if presentedDetailsID == details.id {
            presentedDetailsID = nil
        }
    }
}

struct RailButtonStyle: ButtonStyle {
    /// The button is pressed (true), before it is let go and acts, or let go (false).
    var onPress: ((Bool) -> Void)? = nil

    func makeBody(configuration: Configuration) -> some View {
        RailButtonLabel(configuration: configuration, onPress: onPress)
    }
}

private struct RailButtonLabel: View {
    @Environment(\.isDragLifted) private var lifted
    let configuration: ButtonStyleConfiguration
    let onPress: ((Bool) -> Void)?

    var body: some View {
        configuration.label
            // A row lifted to be dragged is pictured as it was before it was pressed.
            .opacity(configuration.isPressed && !lifted ? 0.78 : 1)
            .onChange(of: configuration.isPressed) { _, pressed in onPress?(pressed) }
    }
}

struct ScrollAwareHoverModifier: ViewModifier {
    @Environment(\.scrollHoverCoordinator) private var coordinator
    @Binding var hovered: Bool
    let token: String

    func body(content: Content) -> some View {
        content
            .onHover { next in
                coordinator.recordHover(next, token: token) { next in
                    if hovered != next {
                        hovered = next
                    }
                }
            }
            .onDisappear {
                coordinator.unregister(token: token)
            }
    }
}

extension View {
    func scrollAwareHover(_ hovered: Binding<Bool>, token: String) -> some View {
        modifier(ScrollAwareHoverModifier(hovered: hovered, token: token))
    }
}

struct PillButtonStyle: ButtonStyle {
    @Environment(\.wovenTheme) private var theme
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @State private var isHovering = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundStyle(WovenPalette.mutedForeground)
            .background(
                configuration.isPressed
                    ? theme.palette.themeSoft
                    : isEnabled && isHovering
                        ? theme.palette.themeWhisper
                        : theme.palette.surface.opacity(reduceTransparency ? 1 : 0.7)
            )
            .clipShape(Capsule())
            .scaleEffect(configuration.isPressed && !reduceMotion ? 0.97 : 1)
            .opacity(isEnabled ? 1 : 0.4)
            .onHover { isHovering = $0 }
    }
}

func agentPresentation(_ agent: WorkspaceAgent) -> AgentPresentation {
    AgentPresentation(
        displayName: agent.runtimeKind == .defaultAgent ? agent.runtimeKind.displayName : agent.displayName,
        iconKey: agent.iconKey
    )
}

func agentDisplayName(_ agent: WorkspaceAgent) -> String {
    agentPresentation(agent).displayName
}

func composerPlaceholder(
    agent: WorkspaceAgent?,
    runtimeKind: AgentRuntimeKind?
) -> String {
    let recipient = agent.map(agentDisplayName)
        ?? runtimeKind?.displayName
        ?? "agent"
    return "Message \(recipient)…"
}

func agentIconGlyph(_ agent: WorkspaceAgent) -> LucideGlyph {
    let key = agentPresentation(agent).iconKey.lowercased()
    switch key {
    case "monitor": return .monitor
    case "circle-user": return .circleUser
    case "user-round": return .userRound
    case "bot": return .bot
    case "cpu": return .cpu
    case "terminal": return .terminal
    case "briefcase": return .briefcase
    case "compass": return .compass
    case "flame": return .flame
    case "rocket": return .rocket
    case "sparkles": return .sparkles
    case "brain": return .brain
    default:
        if key.contains("terminal") || key.contains("codex") { return .terminal }
        if key.contains("briefcase") { return .briefcase }
        if key.contains("compass") { return .compass }
        if key.contains("flame") { return .flame }
        if key.contains("rocket") { return .rocket }
        if key.contains("spark") { return .sparkles }
        if key.contains("brain") { return .brain }
        if key.contains("user") { return .userRound }
        if key.contains("cpu") { return .cpu }
        return .monitor
    }
}

func chatWidthBounds(totalWidth: CGFloat) -> ClosedRange<Double> {
    let contentWidth = max(1, totalWidth - WovenMetrics.separatorWidth)
    let minimum = max(
        Double(WovenMetrics.minimumChatWidthPercent),
        Double(WovenMetrics.chatMinimumWidth / contentWidth * 100)
    )
    let maximum = min(
        Double(WovenMetrics.maximumChatWidthPercent),
        100 - Double(WovenMetrics.assetPaneMinimumWidth / contentWidth * 100)
    )
    if minimum > maximum {
        let midpoint = (minimum + maximum) / 2
        return midpoint...midpoint
    }
    return minimum...maximum
}

func listPreview(_ content: String, limit: Int) -> String {
    guard limit > 0 else { return "" }

    var preview = ""
    preview.reserveCapacity(min(content.utf8.count, limit))
    var characterCount = 0
    var insideTag = false
    var pendingSpace = false

    for character in content {
        if character == "<" {
            insideTag = true
            pendingSpace = true
            continue
        }
        if insideTag {
            if character == ">" {
                insideTag = false
            }
            continue
        }
        if character.isWhitespace {
            pendingSpace = true
            continue
        }
        if pendingSpace, !preview.isEmpty {
            preview.append(" ")
            characterCount += 1
            if characterCount >= limit { break }
        }
        pendingSpace = false
        preview.append(character)
        characterCount += 1
        if characterCount >= limit { break }
    }

    return preview.trimmingCharacters(in: .whitespacesAndNewlines)
}

/// When something happened, as a row shows it: the time today, the weekday for the six days
/// before, then the date.
func shortTime(_ date: Date?) -> String {
    guard let date else { return "" }
    let style = Date.FormatStyle()
    return switch daysAgo(date, calendar: .current) {
    case 0: date.formatted(style.hour().minute())
    case 1...6: date.formatted(style.weekday(.wide))
    default: date.formatted(style.month(.abbreviated).day())
    }
}

/// When something happened, with its time kept: the time today, the weekday and time for the six
/// days before, then the date and time.
func eventTime(_ date: Date, locale: Locale = .current, calendar: Calendar = .current,
               timeZone: TimeZone = .current) -> String {
    var calendar = calendar
    calendar.timeZone = timeZone
    let style = Date.FormatStyle(locale: locale, calendar: calendar, timeZone: timeZone)
    return switch daysAgo(date, calendar: calendar) {
    case 0: date.formatted(style.hour().minute())
    case 1...6: date.formatted(style.weekday(.wide).hour().minute())
    default: date.formatted(Date.FormatStyle(date: .abbreviated, time: .shortened, locale: locale,
                                             calendar: calendar, timeZone: timeZone))
    }
}

/// Calendar days from `date` to today; negative for a later day.
private func daysAgo(_ date: Date, calendar: Calendar) -> Int {
    calendar.dateComponents([.day], from: calendar.startOfDay(for: date),
                            to: calendar.startOfDay(for: .now)).day ?? 0
}

/// The chats, notes and apps in a project: its row shows the total, its hover card each kind it has.
struct ProjectContentCounts: Equatable {
    var chats = 0
    var notes = 0
    var apps = 0
    var total: Int { chats + notes + apps }
    var summary: String {
        let kinds = [(chats, "chat"), (notes, "note"), (apps, "app")].filter { $0.0 > 0 }
        guard !kinds.isEmpty else { return "0 items" }
        return kinds.map { count, noun in "\(count) \(noun)\(count == 1 ? "" : "s")" }.joined(separator: ", ")
    }
}

struct ProjectHoverDetails {
    /// One device the project has a folder on, and that folder's directory.
    struct Device: Hashable {
        let name: String
        let rootPath: String?
        let referencePaths: [String]
        let isDefault: Bool
    }

    let id: String
    let name: String
    let devices: [Device]
    let counts: ProjectContentCounts

    @MainActor
    init(project: ProjectRecord, machines: [Machine], counts: ProjectContentCounts) {
        id = project.id
        name = project.name
        self.counts = counts
        let multiple = project.machineIDs.count > 1
        devices = project.machineIDs.map { machineID in
            let directory = project.current(on: machineID)
            return Device(
                name: machines.first { $0.id == machineID }?.name ?? "Removed device",
                rootPath: directory?.rootPath,
                referencePaths: directory?.referencePaths ?? [],
                isDefault: multiple && project.defaultMachine == machineID
            )
        }
    }

    var accessibilityValue: String {
        ([counts.summary] + devices.flatMap { device in
            [device.name + (device.isDefault ? ", default" : ""), "Root folder: " + (device.rootPath ?? "Not linked")]
                + device.referencePaths.map { "Additional folder: " + $0 }
        }).joined(separator: ", ")
    }
}

struct ProjectHoverCard: View {
    let details: ProjectHoverDetails

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(details.name)
                .font(.system(size: 13, weight: .semibold))
                .lineLimit(3)
                .fixedSize(horizontal: false, vertical: true)
            Text(details.counts.summary)
                .font(.system(size: 11.5))
                .foregroundStyle(WovenPalette.mutedForeground)
            Divider().opacity(0.35)
            ViewThatFits(in: .vertical) {
                devices
                ScrollView { devices }
                    .scrollIndicators(.never)
            }
            .frame(maxHeight: 280, alignment: .top)
            .fixedSize(horizontal: false, vertical: true)
        }
        .foregroundStyle(WovenPalette.foreground)
        .padding(14)
        .frame(width: 260, alignment: .leading)
    }

    private var devices: some View {
        VStack(alignment: .leading, spacing: 12) {
            ForEach(Array(details.devices.enumerated()), id: \.offset) { _, device in
                VStack(alignment: .leading, spacing: 5) {
                    HStack(spacing: 8) {
                        LucideIcon(glyph: .monitor, size: 13)
                            .foregroundStyle(WovenPalette.mutedForeground)
                        Text(device.name).font(.system(size: 12.5, weight: .medium))
                        if device.isDefault {
                            Text("Default")
                                .font(.system(size: 11.5))
                                .foregroundStyle(WovenPalette.mutedForeground)
                        }
                    }
                    path(device.rootPath ?? "Not linked")
                    ForEach(Array(device.referencePaths.enumerated()), id: \.offset) { _, reference in
                        path(reference)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func path(_ value: String) -> some View {
        Text(value)
            .font(.system(size: 12.5))
            .foregroundStyle(WovenPalette.foreground.opacity(0.92))
            .fixedSize(horizontal: false, vertical: true)
    }
}

/// Lays its subviews out in rows, wrapping to a new row when one is full.
struct FlowLayout: Layout {
    let horizontalSpacing: CGFloat
    let verticalSpacing: CGFloat

    func sizeThatFits(
        proposal: ProposedViewSize,
        subviews: Subviews,
        cache: inout ()
    ) -> CGSize {
        let result = layout(subviews: subviews, width: proposal.width ?? .infinity)
        return CGSize(width: proposal.width ?? result.width, height: result.height)
    }

    func placeSubviews(
        in bounds: CGRect,
        proposal: ProposedViewSize,
        subviews: Subviews,
        cache: inout ()
    ) {
        var x = bounds.minX
        var y = bounds.minY
        var lineHeight: CGFloat = 0

        for subview in subviews {
            let size = Self.size(of: subview, within: bounds.width)
            if x > bounds.minX, x + size.width > bounds.maxX {
                x = bounds.minX
                y += lineHeight + verticalSpacing
                lineHeight = 0
            }
            subview.place(
                at: CGPoint(x: x, y: y),
                anchor: .topLeading,
                proposal: ProposedViewSize(size)
            )
            x += size.width + horizontalSpacing
            lineHeight = max(lineHeight, size.height)
        }
    }

    private func layout(subviews: Subviews, width: CGFloat) -> CGSize {
        var x: CGFloat = 0
        var y: CGFloat = 0
        var lineHeight: CGFloat = 0
        var contentWidth: CGFloat = 0

        for subview in subviews {
            let size = Self.size(of: subview, within: width)
            if x > 0, x + size.width > width {
                x = 0
                y += lineHeight + verticalSpacing
                lineHeight = 0
            }
            contentWidth = max(contentWidth, x + size.width)
            x += size.width + horizontalSpacing
            lineHeight = max(lineHeight, size.height)
        }

        return CGSize(width: contentWidth, height: y + lineHeight)
    }

    /// A subview's own size, or, when that is wider than a row, its size
    /// within the row, so it shrinks rather than running out of view.
    private static func size(of subview: LayoutSubview, within width: CGFloat) -> CGSize {
        let size = subview.sizeThatFits(.unspecified)
        guard width.isFinite, size.width > width else { return size }
        return subview.sizeThatFits(ProposedViewSize(width: width, height: nil))
    }
}

/// The Woven Matter cube, as on the app icon.
struct WovenMark: View {
    let height: CGFloat

    var body: some View {
        Canvas { context, size in
            func point(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
                CGPoint(x: x * size.width, y: y * size.height)
            }
            let top = point(0.5, 0), upperRight = point(1, 0.255), lowerRight = point(1, 0.711)
            let bottom = point(0.5, 1), lowerLeft = point(0, 0.711), upperLeft = point(0, 0.255)
            let center = point(0.5, 0.447)
            func face(_ corners: [CGPoint], _ color: Color) {
                var path = Path()
                path.addLines(corners)
                path.closeSubpath()
                context.fill(path, with: .color(color))
            }
            face([top, upperLeft, lowerLeft, center], Color(red: 0.937, green: 0.961, blue: 0.937))
            face([top, upperRight, lowerRight, center], Color(red: 0.361, green: 0.580, blue: 0.467))
            face([center, lowerRight, bottom, lowerLeft], Color(red: 0, green: 0.369, blue: 0.235))
        }
        .frame(width: height * 0.79, height: height)
        .accessibilityHidden(true)
    }
}
