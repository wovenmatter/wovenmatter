import SwiftUI
import WovenProtocol

/// The Inbox: every chat and channel chat from every workspace that
/// is not settled, newest first, under the search field and the one filter
/// control, as on the Mac. Those pinned in the Inbox sit above them under
/// Pinned, the others with a turn running, their own or a subagent's, below
/// them under Working, and the Settled shelf, folded by default, at the bottom.
///
/// Swipe a row from its trailing edge to settle it (a full swipe settles),
/// or from its leading edge to pin it; its context menu has Settle with the
/// chat's usual actions. Settling marks it read and moves it to the shelf at
/// once, and unpins it here; on the shelf the same swipe and the
/// menu Un-settle it. Anything new in a settled thread brings it back. It is
/// drawn from what the UI already reads and has no request of its own.
struct InboxList: View {
    @Bindable var model: MobileModel
    /// Opens a chat, by its session.
    let onOpenChat: (String) -> Void
    /// Opens a channel's main chat or one of its threads.
    let onOpenChannel: (ChannelTarget) -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.wovenTheme) private var theme
    @State private var actions = HomeItemActions()
    @State private var query = ""
    /// The filter, and which sections are folded, kept for the session.
    @SceneStorage("wovenmatter.mobile.inbox.filter") private var filter = InboxFilter()
    @SceneStorage("wovenmatter.mobile.inbox.pinned-open") private var pinnedOpen = true
    @SceneStorage("wovenmatter.mobile.inbox.working-open") private var workingOpen = true
    /// The Settled shelf starts folded and stays as it was left, as on the Mac.
    @AppStorage("wovenmatter.mobile.inbox.settled-open") private var settledOpen = false
    /// Settled rows shown before Show more.
    @State private var settledLimit = 10
    @ScaledMetric(relativeTo: .body) private var logo: CGFloat = 22

    private var app: ApplicationModel { model.app }
    private var places: HomePlaces { HomePlaces(model: model) }
    private var menus: HomeMenus { HomeMenus(model: model, actions: actions) }
    /// Rows leave and arrive gently, and simply appear under Reduce Motion.
    private var motion: Animation? { reduceMotion ? nil : .easeOut(duration: 0.22) }

    var body: some View {
        let content = InboxContent(model: model, query: query, filter: filter)
        VStack(spacing: 0) {
            TabRootHeader(title: "Inbox", subtitle: content.count == 1 ? "1 chat" : "\(content.count) chats") {
                Menu {
                    NewChatMenuItems(model: model)
                } label: {
                    LucideIcon(glyph: .squarePen, size: 20).frame(width: 44, height: 44)
                }
                .accessibilityLabel("New Chat")
                .accessibilityIdentifier("inbox-new-chat")
            }
            HStack(spacing: 8) {
                WovenSearchField(text: $query, prompt: "Search inbox")
                    .accessibilityIdentifier("inbox-search")
                InboxFilterMenu(filter: $filter, devices: devices, projects: places.projects,
                                channels: app.channels.hasChannels ? app.channels.channels : nil,
                                groups: app.channels.groups)
            }
            .padding(.horizontal, 16)
            .padding(.top, 4)
            .padding(.bottom, 6)
            .frame(maxWidth: 760)
            .frame(maxWidth: .infinity)
            List {
                if app.workspace.workspaceOverview != nil { sections(content) }
            }
            .homeList()
            .scrollDismissesKeyboard(.immediately)
            .refreshable { await app.workspace.refresh() }
            .animation(motion, value: content.rowIDs)
            // Rows keep the hairline colour they were made with, so a new theme makes them again.
            .id(theme)
            .accessibilityIdentifier("inbox-list")
        }
        .onChange(of: choices, initial: true) { _, choices in
            let kept = filter.keeping(choices)
            if kept != filter { filter = kept }
        }
        .homeItemPrompts(actions, model: model)
    }

    // MARK: Sections

    @ViewBuilder private func sections(_ content: InboxContent) -> some View {
        if content.isEmpty {
            InboxEmptyState(title: "No chats yet",
                            caption: "Your chats and channel chats show here until you settle them.",
                            glyph: .messageSquare, identifier: "inbox-empty-no-chats")
                .modifier(InboxListRow(separated: false))
        } else {
            if content.count == 0 { emptyState.modifier(InboxListRow(separated: false)) }
            if !content.pinned.isEmpty {
                heading("Pinned", expanded: pinnedOpen, identifier: "inbox-pinned") { pinnedOpen.toggle() }
                if pinnedOpen {
                    let ids = content.pinned.map(\.sessionID)
                    ForEach(content.pinned) { item in
                        row(item, first: item.id == content.pinned.first?.id, neighbors: PinnedNeighbors(item.sessionID, in: ids))
                    }
                }
                if !content.threads.isEmpty { pinnedSeparator }
            }
            ForEach(content.threads) { row($0, first: $0.id == content.threads.first?.id) }
            if !content.working.isEmpty {
                heading("Working", count: content.working.count, expanded: workingOpen, identifier: "inbox-working") {
                    workingOpen.toggle()
                }
                if workingOpen {
                    ForEach(content.working) { row($0, first: $0.id == content.working.first?.id) }
                }
            }
            if !content.settled.isEmpty { shelf(content.settled) }
        }
    }

    /// Nothing to settle: the search or the filter hides it, or all is settled.
    @ViewBuilder private var emptyState: some View {
        if !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            InboxEmptyState(title: "No chats match", caption: "Try other words, or clear the search.",
                            identifier: "inbox-empty-search")
        } else if filter.isFiltering {
            VStack(spacing: 0) {
                InboxEmptyState(title: "Nothing to settle here", caption: "The filter hides every other chat.",
                                identifier: "inbox-empty-filter")
                Button("Clear filters") { filter.clear() }
                    .buttonStyle(WovenQuietButtonStyle())
                    .padding(.bottom, 16)
                    .accessibilityIdentifier("inbox-empty-clear-filters")
            }
            .frame(maxWidth: .infinity)
        } else {
            InboxEmptyState(title: "All settled", caption: "Anything new in a chat brings it back here.",
                            glyph: .circleCheck, identifier: "inbox-empty-settled")
        }
    }

    /// Settled threads, newest first: ten, then Show more.
    @ViewBuilder private func shelf(_ settled: [InboxItem]) -> some View {
        heading("Settled", count: settled.count, expanded: settledOpen, identifier: "inbox-settled") {
            settledOpen.toggle()
            settledLimit = 10
        }
        if settledOpen {
            ForEach(Array(settled.prefix(settledLimit))) { row($0, settled: true, first: $0.id == settled.first?.id) }
            if settled.count > settledLimit {
                let more = min(25, settled.count - settledLimit)
                Button {
                    withAnimation(motion) { settledLimit += 25 }
                } label: {
                    HStack(spacing: 6) {
                        LucideIcon(glyph: .chevronDown, size: 12)
                        Text("Show \(more) more").font(.footnote.weight(.medium))
                        Spacer(minLength: 0)
                    }
                    .foregroundStyle(WovenPalette.mutedForeground)
                    .padding(.horizontal, 6)
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("inbox-settled-more")
                .modifier(InboxListRow(separated: false))
            }
        }
    }

    private func heading(_ title: String, count: Int? = nil, expanded: Bool, identifier: String,
                         toggle: @escaping () -> Void) -> some View {
        InboxSectionHeading(title: title, count: count, expanded: expanded, identifier: identifier) {
            withAnimation(motion) { toggle() }
        }
        .padding(.top, 6)
        .modifier(InboxListRow(separated: false))
    }

    /// The line under the pinned threads.
    private var pinnedSeparator: some View {
        Rectangle().fill(theme.palette.border).frame(height: 1)
            .padding(.horizontal, 6)
            .padding(.vertical, 8)
            .modifier(InboxListRow(separated: false))
    }

    // MARK: Rows

    /// `first` is the first row under a heading or the search field, with no hairline above it.
    @ViewBuilder private func row(_ item: InboxItem, settled: Bool = false, first: Bool,
                                  neighbors: PinnedNeighbors? = nil) -> some View {
        switch item {
        case .chat(let chat):
            InboxRow(title: chat.title, place: places.place(of: chat), date: item.date, unread: chat.unread,
                     isPinned: item.isPinned, activity: InboxContent.activity(item, model: model), settled: settled,
                     identifier: "inbox-chat-\(chat.id)") {
                AgentIcon(runtime: chat.runtimeKind, size: logo)
            } action: {
                onOpenChat(chat.id)
            }
            .contextMenu {
                settleButton(item, glyph: false)
                Divider()
                menus.chat(chat, pin: pin(item, neighbors: neighbors))
            }
            .modifier(InboxRowGestures(settle: settleButton(item), pin: pinButton(item), first: first))
        case .channel(let chat):
            let label = InboxChannelChatLabel(chat)
            InboxRow(title: label.title, place: label.place, date: item.date, unread: chat.unread,
                     isPinned: item.isPinned, activity: InboxContent.activity(item, model: model),
                     settled: settled, identifier: "inbox-channel-\(chat.sessionID)") {
                HomeGlyph(glyph: label.glyph)
            } action: {
                // Opening a channel chat reads it, as on the Mac.
                app.channels.markRead(chat.target)
                onOpenChannel(chat.target)
            }
            .contextMenu {
                settleButton(item, glyph: false)
                let pin = pin(item, neighbors: neighbors)
                PinMenuButtons(isPinned: pin.isPinned, neighbors: pin.neighbors, onSetPinned: pin.setPinned, onMove: pin.move)
                if chat.kind == .thread { menus.thread(chat.target, title: chat.title) }
            }
            .modifier(InboxRowGestures(settle: settleButton(item), pin: pinButton(item), first: first))
        }
    }

    /// Settle, or Un-settle on the shelf. Settling unpins it too.
    /// Swipes show the glyph; the context menu has only words, as the chat's
    /// other actions there do.
    @ViewBuilder private func settleButton(_ item: InboxItem, glyph: Bool = true) -> some View {
        if item.isSettled {
            Button { unsettle(item) } label: { InboxActionLabel(title: "Un-settle", glyph: glyph ? .rotate : nil) }
                .accessibilityIdentifier("inbox-unsettle-\(item.sessionID)")
        } else {
            Button { settle(item) } label: { InboxActionLabel(title: "Settle", glyph: glyph ? .check : nil) }
                .accessibilityIdentifier("inbox-settle-\(item.sessionID)")
        }
    }

    private func pinButton(_ item: InboxItem) -> some View {
        Button { setPinned(item, !item.isPinned) } label: {
            InboxActionLabel(title: item.isPinned ? "Unpin" : "Pin", glyph: .pin)
        }
        .accessibilityIdentifier("inbox-pin-\(item.sessionID)")
    }

    private func pin(_ item: InboxItem, neighbors: PinnedNeighbors?) -> RowPin {
        RowPin(isPinned: item.isPinned, neighbors: neighbors,
               setPinned: { setPinned(item, $0) },
               move: { neighbor in
                   withAnimation(motion) { app.workspace.moveInboxPin(id: item.sessionID, to: neighbor) }
               })
    }

    /// Pins it in the Inbox alone, which brings a settled one back.
    private func setPinned(_ item: InboxItem, _ pinned: Bool) {
        withAnimation(motion) { app.workspace.setInboxPinned(id: item.sessionID, pinned: pinned) }
    }

    /// Marks it read and moves it to the shelf at once; settling unpins it too.
    private func settle(_ item: InboxItem) {
        withAnimation(motion) { app.workspace.setSettled(id: item.sessionID, settled: true) }
    }

    private func unsettle(_ item: InboxItem) {
        withAnimation(motion) { app.workspace.setSettled(id: item.sessionID, settled: false) }
    }

    // MARK: Filter

    /// This device, then each machine.
    private var devices: [InboxDevice] {
        let owners = (places.deviceID.map { [$0] } ?? []) + app.machines.connectedMachines.map(\.id)
        return owners.map { InboxDevice(id: $0, name: places.title(of: $0)) }
    }

    /// What the filter can still choose, so none points at a device, project,
    /// channel or group that is gone. Unknown until each has loaded.
    private var choices: InboxFilter.Choices {
        var choices = InboxFilter.Choices()
        if let overview = app.workspace.workspaceOverview {
            choices.machines = Set(app.machines.machines.map(\.id) + (places.deviceID.map { [$0] } ?? []))
            choices.projects = Set(overview.projects.map(\.id))
        }
        let channels = app.channels
        if channels.hasLoadedChannels {
            choices.channels = Set(channels.channels.map(\.id))
            choices.groups = Set(channels.groups.map(\.id))
        }
        return choices
    }
}

/// A row's swipes: Settle (or Un-settle) from the trailing edge, where a full
/// swipe does it, and Pin from the leading edge.
private struct InboxRowGestures<Settle: View, Pin: View>: ViewModifier {
    let settle: Settle
    let pin: Pin
    let first: Bool
    @Environment(\.wovenTheme) private var theme

    func body(content: Content) -> some View {
        content
            .swipeActions(edge: .trailing, allowsFullSwipe: true) { settle.tint(WovenPalette.primary) }
            .swipeActions(edge: .leading) { pin.tint(theme.palette.themeAccent) }
            .accessibilityActions {
                settle
                pin
            }
            .modifier(InboxListRow(separated: true))
            .listRowSeparator(first ? .hidden : .visible, edges: .top)
    }
}

/// An Inbox list row: the page's own colour, the rows' own padding, and a
/// hairline under each thread.
private struct InboxListRow: ViewModifier {
    let separated: Bool
    @Environment(\.wovenTheme) private var theme

    func body(content: Content) -> some View {
        content
            .listRowBackground(Color.clear)
            .listRowInsets(EdgeInsets(top: 0, leading: 10, bottom: 0, trailing: 10))
            .listRowSeparator(separated ? .visible : .hidden)
            .listRowSeparatorTint(theme.palette.border)
            // A plain list also rules off its section; the search field already does.
            .listSectionSeparator(.hidden)
    }
}

/// An action's words, with its glyph where one is shown.
private struct InboxActionLabel: View {
    let title: String
    let glyph: LucideGlyph?

    var body: some View {
        if let glyph { Label(title, glyph: glyph) } else { Text(title) }
    }
}
