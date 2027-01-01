import SwiftUI
import WovenProtocol

struct AssetPane: View {
    @Bindable var model: ApplicationModel
    @Bindable var assets: WorkspaceAssetSession
    let compact: Bool
    @Binding var noteOnLeft: Bool
    @Binding var focused: Bool
    let reservesLeadingRailControlSpace: Bool
    let reservesTrailingRailControlSpace: Bool
    let newlyCreatedNoteID: String?
    let onNewNoteFocusHandled: (String) -> Void
    let onBack: () -> Void
    @State private var showingLive = false
    @Environment(\.wovenTheme) private var theme

    private var notes: [WorkspaceNoteRecord] { model.workspace.workspaceOverview?.notes ?? [] }
    var body: some View {
        let _ = assets.pageRevision
        VStack(spacing: 0) {
            HStack(spacing: 4) {
                if compact { control("Back to chat", symbol: "chevron.left", action: onBack) }
                ScrollView(.horizontal) {
                    HStack(spacing: 3) {
                        ForEach(assets.tabs.tabs) { tab in
                            HStack(spacing: 4) {
                                Button {
                                    assets.select(tab)
                                } label: {
                                    HStack(spacing: 5) {
                                        Image(systemName: icon(tab))
                                        Text(assets.title(for: tab, notes: notes)).lineLimit(1)
                                    }
                                    .padding(.leading, 9)
                                    .frame(maxWidth: 140, alignment: .leading)
                                    .frame(height: WovenMetrics.assetToolbarControlHeight)
                                    .contentShape(Rectangle())
                                }.buttonStyle(.plain)
                                Button { close(tab) } label: {
                                    Image(systemName: "xmark").font(.system(size: 12))
                                        .frame(width: WovenMetrics.assetToolbarControlWidth,
                                               height: WovenMetrics.assetToolbarControlHeight)
                                }
                                .buttonStyle(WovenIconButtonStyle())
                                .help("Close tab")
                                .accessibilityLabel("Close \(assets.title(for: tab, notes: notes))")
                            }
                            .font(.system(size: 11.5, weight: assets.tabs.selected == tab ? .medium : .regular))
                            .background(assets.tabs.selected == tab ? theme.palette.workspace : .clear)
                            .clipShape(RoundedRectangle(cornerRadius: 7))
                            .help(assets.title(for: tab, notes: notes))
                            .accessibilityAddTraits(assets.tabs.selected == tab ? .isSelected : [])
                        }
                    }
                }.scrollIndicators(.never)
                if model.machines.machines.contains(where: { model.settings.values[BackgroundAccess.key(machine: $0.id)]?.bool == true }) {
                    control("Live browsers", symbol: "rectangle.on.rectangle") { showingLive = true }
                }
                if !assets.outsideTabs.tabs.isEmpty {
                    control("Outside agents’ browser", symbol: "globe") { assets.showsOutsideBrowser = true }
                }
                control("New browser tab", symbol: "plus") { assets.openBrowser() }
                if !compact {
                    control(noteOnLeft ? "Move tabs right" : "Move tabs left",
                            symbol: noteOnLeft ? "arrow.right" : "arrow.left") { noteOnLeft.toggle() }
                    control(focused ? "Restore chat and tabs" : "Focus tabs",
                            symbol: focused ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right") {
                        focused.toggle()
                    }
                }
                control("Hide tabs", symbol: "rectangle.righthalf.inset.filled") { assets.tabs.hide() }
            }
            .padding(.leading, reservesLeadingRailControlSpace ? 56 : 10)
            .padding(.trailing, reservesTrailingRailControlSpace ? 56 : 10)
            .frame(height: WovenMetrics.assetToolbarControlHeight)
            .padding(.vertical, WovenMetrics.assetToolbarVerticalPadding)
            Rectangle().fill(theme.palette.border).frame(height: 1)
            Group {
                switch assets.tabs.selected {
                case .note(let id):
                    if let note = notes.first(where: { $0.id == id }) {
                        DesktopNotePane(
                            model: model, note: note,
                            focusesTitleOnAppear: note.id == newlyCreatedNoteID,
                            onInitialFocusHandled: { onNewNoteFocusHandled(note.id) }
                        ).id(id)
                    } else {
                        ContentUnavailableView("Note unavailable", systemImage: "doc")
                    }
                case .browser(let id):
                    if let page = assets.pages[id] {
                        BrowserPane(page: page, revision: assets.pageRevision, machines: model.machines.machines,
                                    move: { assets.move(id, to: $0) }, clearSignIns: { assets.clearSignIns() },
                                    signInSync: assets.signInSync)
                            .id(ObjectIdentifier(page))
                    } else {
                        // A tab last open on another Mac opens here once chosen.
                        Color.clear.onAppear { assets.showing(id) }
                    }
                case .document(let id):
                    if let url = assets.documents[id] {
                        DocumentPane(url: url).id(id)
                    }
                case nil: EmptyView()
                }
            }.frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background(theme.palette.workspace)
        .sheet(isPresented: $showingLive) { LiveBrowserView(model: model) }
        .background {
            Group {
                Button("") {
                    if let selected = assets.tabs.selected { close(selected) }
                }.keyboardShortcut("w", modifiers: .command)
            }.hidden().accessibilityHidden(true)
        }
    }

    private func icon(_ tab: WorkspaceAssetTabs.Tab) -> String {
        switch tab {
        case .browser: "globe"
        case .note: "doc.text"
        case .document: "doc.richtext"
        }
    }
    private func close(_ tab: WorkspaceAssetTabs.Tab) { assets.close(tab) }
    private func control(_ title: String, symbol: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol).font(.system(size: 12))
                .frame(width: WovenMetrics.assetToolbarControlWidth,
                       height: WovenMetrics.assetToolbarControlHeight)
        }
        .buttonStyle(WovenIconButtonStyle()).help(title).accessibilityLabel(title)
    }
}

/// Outside MCP clients have no chat. Their pages are available to inspect
/// without adding a page to a chat or including it in a message.
struct OutsideBrowserPane: View {
    let assets: WorkspaceAssetSession
    let model: ApplicationModel
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        let strip = assets.outsideTabs
        VStack {
            HStack {
                Text("Outside agents’ browser").font(.headline)
                Spacer()
                Button("Done") { dismiss() }
            }
            ScrollView(.horizontal) {
                HStack {
                    ForEach(strip.browserIDs, id: \.self) { id in
                        Button(assets.title(for: .browser(id), notes: [])) {
                            assets.focusAutomationBrowser(id, for: .outside)
                        }.lineLimit(1).frame(maxWidth: 180)
                        Button { assets.close(.browser(id)) } label: { Image(systemName: "xmark") }
                            .accessibilityLabel("Close tab")
                    }
                }
            }
            if case .browser(let id) = strip.selected ?? strip.tabs.first {
                if let page = assets.pages[id] {
                    BrowserPane(page: page, revision: assets.pageRevision, machines: model.machines.machines,
                                move: { assets.move(id, to: $0) }, clearSignIns: { assets.clearSignIns() },
                                signInSync: assets.signInSync).id(ObjectIdentifier(page))
                } else {
                    Color.clear.task(id: id) { assets.showing(id) }
                }
            } else {
                ContentUnavailableView("No open tabs", systemImage: "globe")
            }
        }.padding().frame(width: 780, height: 540)
    }
}
