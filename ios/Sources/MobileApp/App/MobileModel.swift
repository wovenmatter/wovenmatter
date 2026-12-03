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
        case home, bots, inbox

        var id: String { rawValue }

        var title: String {
            switch self {
            case .home: "Home"
            case .bots: "Bots"
            case .inbox: "Inbox"
            }
        }

        var glyph: LucideGlyph {
            switch self {
            case .home: .house
            case .bots: .bot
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
    /// Settings, over whatever tab is showing.
    var settingsPresented = false
    /// The Settings page to open on, for a link elsewhere in the app (a
    /// composer setup notice, say). The Settings root reads and clears it.
    var settingsDestination: SettingsDestination?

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

    /// Shows a new chat with `target`; its session starts with the first message.
    func newChat(_ target: ChatTarget) {
        chat.newChat(target)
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

    /// Opens Settings, on `destination` when one is given.
    func openSettings(_ destination: SettingsDestination? = nil) {
        settingsDestination = destination
        settingsPresented = true
    }
}

/// A Settings page another part of the app links to.
enum SettingsDestination: Hashable {
    /// Where Quick Chat's model providers are signed in on this device.
    case modelProviders
    /// Where a web search key is added for Quick Chat.
    case webSearch
    /// Connecting to the Mac a scanned or opened link names.
    case connect(ConnectionCode)
    /// The connect screen, with no code yet.
    case connectMachine
}
