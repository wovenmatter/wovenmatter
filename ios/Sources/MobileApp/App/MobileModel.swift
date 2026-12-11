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
        case home, library, usage, inbox

        var id: String { rawValue }

        var title: String {
            switch self {
            case .home: "Home"
            case .library: "Library"
            case .usage: "Usage"
            case .inbox: "Inbox"
            }
        }

        var glyph: LucideGlyph {
            switch self {
            case .home: .house
            case .library: .libraryBig
            case .usage: .barChart
            case .inbox: .inbox
            }
        }
    }

    /// The shared stores and connections, as the Mac UI has them.
    let app = ApplicationModel()
    /// The in-app core: the UI's own server on this device.
    let device = DeviceCore()
    /// The open chat and the drafts. There is one, so one chat page.
    let chat: ChatModel

    var tab: Tab = .home
    /// Each tab's own navigation stack; reselecting a tab empties its stack.
    var paths: [Tab: [MobileRoute]] = [:]
    /// Connecting to the person's machines, as the Devices and Connect pages show it.
    let connector = MachineConnector()

    init() {
        chat = ChatModel(app: app)
    }

    /// This device's identifier: the machine the local connection's core
    /// answers as. Quick Chat sessions belong to it.
    var deviceID: String? { app.server?.remote?.machine.id }

    /// Starts the device's core and connects the stores to it.
    func start() async {
        do {
            app.connect(try await device.start())
        } catch {
            return app.fail(error.localizedDescription)
        }
        // Each finished dictation is saved to the library, as on a Mac.
        app.settings.configureDictationHistory()
        #if DEBUG
        // Development: connect to the Mac a connection code names at launch.
        if let text = ProcessInfo.processInfo.environment["WOVENMATTER_CONNECT_CODE"], let code = ConnectionCode(text) {
            try? await device.add(code)
        }
        #endif
    }

    /// A chat, a bot's page or an artifact is showing, with the bottom bar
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

    /// Shows a chat on the showing tab's stack.
    func open(sessionID: String) {
        chat.open(sessionID)
        showChat()
    }

    /// Shows a new Quick Chat on this device; its session starts with the first message.
    func newQuickChat() {
        chat.startQuickChat()
        showChat()
    }

    /// Shows a new chat in `project`, or in none, with the harness last used.
    func newChat(in project: ProjectRecord?) {
        chat.startChat(in: project)
        showChat()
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

    /// Shows a bot's channel or thread, or the Forum, on the showing tab's stack.
    func open(bot target: BotTarget) {
        guard paths[tab]?.last != .bot(target) else { return }
        push(.bot(target))
    }

    /// Shows Settings on the showing tab's stack: Home's Settings button.
    func openSettings() {
        guard paths[tab]?.last != .settingsList else { return }
        push(.settingsList)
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

    /// Connects to the Mac a scanned or opened link names.
    func connect(_ code: ConnectionCode) {
        openConnect()
        connector.connect(code, model: self) { [self] in
            // Connecting again from its own page returns to the devices.
            remove(.settings(.connect))
        }
    }
}
