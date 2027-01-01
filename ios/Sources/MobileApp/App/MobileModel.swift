import Network
import Observation
import SwiftUI
import WovenProtocol

/// The iPhone and iPad app's root: the shared client layer (`app`), the
/// device's own core it talks to, and which tab and page are showing. The
/// stores do the work; this only routes between the tabs.
@MainActor
@Observable
final class MobileModel {
    enum Tab: String, CaseIterable, Identifiable {
        case settings, usage, home, library, inbox

        var id: String { rawValue }

        var title: String {
            switch self {
            case .settings: "Settings"
            case .usage: "Usage"
            case .home: "Home"
            case .library: "Library"
            case .inbox: "Inbox"
            }
        }

        var glyph: LucideGlyph {
            switch self {
            case .settings: .settings
            case .usage: .barChart
            case .home: .house
            case .library: .libraryBig
            case .inbox: .inbox
            }
        }
    }

    /// The shared stores and connections, as the Mac UI has them.
    let app = ApplicationModel()
    /// The in-app core: the UI's own server on this device.
    let device = DeviceCore()
    /// Each stack owns its selection and drafts. Live sessions are shared.
    private let chats: [Tab: ChatModel]
    private var chat: ChatModel { chat(in: tab) }
    func chat(in tab: Tab) -> ChatModel { chats[tab]! }

    @ObservationIgnored private var pendingLink: ConnectionCode?
    @ObservationIgnored private let monitor = NWPathMonitor()

    var tab: Tab = .home
    /// Each tab's own navigation stack; reselecting a tab empties its stack.
    var paths: [Tab: [MobileRoute]] = [:]
    /// Connecting to the person's machines, as the Devices and Connect pages show it.
    let connector = MachineConnector()

    init() {
        let stores = app
        chats = Dictionary(uniqueKeysWithValues: Tab.allCases.map { ($0, ChatModel(app: stores)) })
    }

    /// This device's identifier: the machine the local connection's core
    /// answers as. Pi Durable sessions belong to it.
    var deviceID: String? { app.server?.remote?.machine.id }

    /// Starts the device's core and connects the stores to it.
    func start() async {
        do {
            app.connect(try await device.start { [weak self] in
                Task { @MainActor in
                    self?.app.machineConnections?.removeRemotes()
                    self?.app.fail("This device was removed. Reopen Woven Matter to finish resetting its library.")
                }
            })
        } catch {
            return app.fail(error.localizedDescription)
        }
        // Each finished dictation is saved to the library, as on a Mac.
        app.settings.configureDictationHistory()
        monitor.pathUpdateHandler = { [weak self] path in
            guard path.status == .satisfied else { return }
            Task { @MainActor in
                self?.retryRemotes()
                await self?.device.retryOffline()
            }
        }
        monitor.start(queue: DispatchQueue(label: "woven.routes"))
        if let code = pendingLink {
            pendingLink = nil
            openLink(code)
        }
        #if DEBUG
        // Development: connect at launch to an instance on this Mac's loopback, in
        // the Simulator, or else to the Mac a connection code names. Never to both.
        switch DeviceNetwork.current {
        case .loopback:
            if let port = DeviceNetwork.loopbackPort { _ = try? await device.add(loopbackPort: port) }
        case .tailnet:
            if let text = ProcessInfo.processInfo.environment["WOVENMATTER_CONNECT_CODE"], let code = ConnectionCode(text) {
                _ = try? await device.add(code)
            }
        }
        // Development and UI tests: show the App with this HTML, kept in the library from its first launch.
        if let html = ProcessInfo.processInfo.environment["WOVENMATTER_SHOW_APP"] { await showLaunchApp(html) }
        #endif
    }

    #if DEBUG
    private func showLaunchApp(_ html: String) async {
        let title = "Launch App"
        // The stores connect to the core a moment after it starts.
        var kept: [Artifact]?
        for _ in 0..<50 where kept == nil {
            kept = try? await app.server?.call(ListArtifacts())
            if kept == nil { try? await Task.sleep(for: .milliseconds(200)) }
        }
        guard let kept, let server = app.server else { return }
        for artifact in kept where artifact.title == title {
            let body = try? await server.call(ReadArtifact(artifactID: artifact.id)).body
            if body.flatMap(NoteDocument.decode)?.html == html { return open(artifactID: artifact.id) }
        }
        var document = NoteDocument(kind: .html)
        document.html = html
        guard let body = try? document.encoded(),
              let id = try? await server.call(CreateArtifact(kind: .html, title: title, body: body)).artifact.id else { return }
        open(artifactID: id)
    }
    #endif

    /// A chat, a channel's page or an artifact is showing, with the bottom bar
    /// gone to make room for the keyboard.
    var barHidden: Bool { paths[tab]?.last?.hidesBar == true }

    /// Chooses a tab; choosing the one showing returns it to its root.
    func select(_ tab: Tab) {
        if self.tab == tab { paths[tab] = [] }
        self.tab = tab
    }

    /// Pushes a page onto the showing tab's stack.
    func push(_ route: MobileRoute) {
        paths[tab, default: []].append(route)
    }

    /// Takes a page out of every stack: an artifact or chat removed anywhere.
    func remove(_ route: MobileRoute) {
        for tab in Tab.allCases where paths[tab]?.contains(route) == true {
            paths[tab]?.removeAll { $0 == route }
        }
    }

    /// Shows a chat, or a channel's chat, on the showing tab's stack.
    func open(sessionID: String) {
        if let chat = app.channels.savedChats.first(where: { $0.session.id == sessionID }) {
            return open(channel: ChannelTarget(machineID: app.channels.machineID(of: chat.channelID) ?? "", channelID: chat.channelID,
                                               conversationID: chat.kind == .main ? nil : chat.conversationID))
        }
        chat.open(sessionID)
        showChat()
    }

    /// Shows a new chat in `project`, or in none, with the harness last used.
    func newChat(in project: ProjectRecord?) {
        chat.startChat(in: project)
        showChat()
    }

    func askAboutVaultItem(_ prompt: String, attachment: AgentMessageAttachmentDraft?) {
        newChat(in: nil)
        if let attachment { chat.attachments[chat.draftKey, default: []].append(attachment) }
        let existing = chat.drafts[chat.draftKey] ?? ""
        chat.drafts[chat.draftKey] = existing.isEmpty ? prompt : existing + "\n\n" + prompt
    }

    /// Shows the chat page with the chat open now. Already on top, it switches
    /// in place; deeper in the stack, it moves to the top, so back returns to
    /// where the person was.
    func showChat() {
        var path = paths[tab] ?? []
        guard path.last != .chat else { return }
        path.removeAll { $0 == .chat }
        path.append(.chat)
        paths[tab] = path
    }

    /// Shows an artifact on the showing tab's stack.
    func open(artifactID: String) {
        guard paths[tab]?.last != .artifact(artifactID) else { return }
        push(.artifact(artifactID))
    }

    /// Shows a channel's main chat or thread on the showing tab's stack.
    func open(channel target: ChannelTarget) {
        guard paths[tab]?.last != .channel(target) else { return }
        push(.channel(target))
    }

    /// Shows a Settings page on the showing tab's stack, for a link from
    /// another page: back returns to it.
    func openSettings(_ page: SettingsPage) {
        guard paths[tab]?.last != .settings(page) else { return }
        push(.settings(page))
    }

    /// Opens the Devices page, which with no machine yet is the connect screen.
    func openConnect() {
        openSettings(app.machines.isConnected ? .connect : .devices)
    }

    /// An external URL can come from anywhere. Show its destination and
    /// wait for Connect, including when the camera launched a closed app.
    func openLink(_ code: ConnectionCode) {
        guard app.server != nil else {
            pendingLink = code
            return
        }
        connector.prepare(code)
        openSettings(.connect)
    }

    func retryRemotes() {
        guard let connections = app.machineConnections else { return }
        for connection in connections.remotes.values { connection.retryNow() }
    }

    func removeChannelChat(_ target: ChannelTarget) {
        for tab in paths.keys { paths[tab]?.removeAll { $0 == .channel(target) } }
    }

    /// Closes a deleted channel's pages: its main chat's and its threads'.
    func removeChannel(_ id: String) {
        for tab in paths.keys {
            paths[tab]?.removeAll { if case .channel(let target) = $0 { target.channelID == id } else { false } }
        }
    }

    func removeChat(_ id: String) {
        for (tab, chat) in chats where chat.sessionID == id {
            paths[tab]?.removeAll { $0 == .chat }
        }
    }
}
