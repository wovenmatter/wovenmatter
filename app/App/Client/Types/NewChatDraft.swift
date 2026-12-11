import Foundation
import WovenProtocol

/// A new chat before its first message. It lives in this window only:
/// nothing is saved or started on any machine until the first Send starts
/// it there with everything chosen in it (`StartSession`).
struct NewChatDraft: Equatable {
    /// The machine it runs on: its folder's, else this Mac.
    var machineID: String
    var folderID: String?
    /// Its folder's project.
    private(set) var projectID: String?
    var runtime: RuntimeKind
    /// The model, thinking level and permission mode chosen in it. The rest
    /// are what a new chat with its runtime takes on its machine.
    var chosen = SessionSettingsChange()
    /// The Woven tools chosen in it; nil for its runtime's defaults for new chats.
    var tools: Set<WorkspaceToolGroup>?
    /// Whether it starts in a new worktree, as chosen in it; nil for its project's
    /// setting. Moving it to another project drops it.
    var worktree: Bool?
    /// The chat it forks, for a fork or a side chat, which keeps that chat's
    /// machine, folder and harness.
    var fork: NewChatFork?

    /// Where its text and attachments are kept among the chats' drafts.
    static func draftKey(_ panelID: ChatPanelID) -> String { "new-chat:" + panelID.rawValue }

    /// A new chat in `folderID` (on its machine), else on `thisMachineID`,
    /// with the harness `harness` picks there.
    init(folder: WorkspaceFolderRecord?, thisMachineID: String, harness: (String) -> RuntimeKind) {
        machineID = folder?.machineID ?? thisMachineID
        folderID = folder?.id
        projectID = folder?.projectID
        runtime = harness(machineID)
    }

    /// A fork of `chat` after the turn of the item `through` (its newest
    /// ended turn without one), or a side chat of it, starting with the
    /// chat's own model, thinking level and permission mode.
    init(forking chat: WorkspaceConversationRecord, through: String?, sideChat: Bool) {
        machineID = chat.machineID
        folderID = chat.folderID
        runtime = chat.runtime
        chosen = SessionSettingsChange(model: chat.model, thinking: chat.thinking, permission: chat.permission)
        fork = NewChatFork(sessionID: chat.id, through: through, sideChat: sideChat)
    }

    /// Moves it to `folder`, else to `thisMachineID` without a folder. On
    /// another machine it keeps its harness where that is ready there, else
    /// takes the one `harness` picks; what was chosen for the harness here
    /// is dropped with it.
    mutating func move(to folder: WorkspaceFolderRecord?, thisMachineID: String,
                       harness: (_ machineID: String, _ preferred: RuntimeKind) -> RuntimeKind) {
        move(to: folder, on: folder?.machineID ?? thisMachineID, harness: harness)
    }

    /// Moves it to `machine`, into `folder` there or into none, as above.
    mutating func move(to folder: WorkspaceFolderRecord?, on machine: String,
                       harness: (_ machineID: String, _ preferred: RuntimeKind) -> RuntimeKind) {
        if folder?.projectID != projectID { worktree = nil }
        folderID = folder?.id
        projectID = folder?.projectID
        guard machine != machineID else { return }
        machineID = machine
        runtime = harness(machine, runtime)
        chosen = SessionSettingsChange()
        tools = nil
    }

    /// Changes its harness; what was chosen for the last one is dropped.
    mutating func choose(_ runtime: RuntimeKind) {
        guard runtime != self.runtime else { return }
        self.runtime = runtime
        chosen = SessionSettingsChange()
        tools = nil
    }
}

/// The chat a new chat forks (`ForkSession`).
struct NewChatFork: Equatable {
    let sessionID: String
    /// An item of the turn it forks after; nil for the chat's newest ended turn.
    let through: String?
    let sideChat: Bool
}

/// The harness each new chat was last started with, on each machine and on
/// any, kept on this Mac.
enum NewChatHarnessMemory {
    private static let key = "wovenmatter.new-chat.harness"

    static func last(on machineID: String?, defaults: UserDefaults = .standard) -> RuntimeKind? {
        defaults.string(forKey: machineID.map { key + "." + $0 } ?? key).map(RuntimeKind.init(rawValue:))
    }

    static func remember(_ runtime: RuntimeKind, on machineID: String, defaults: UserDefaults = .standard) {
        defaults.set(runtime.rawValue, forKey: key + "." + machineID)
        defaults.set(runtime.rawValue, forKey: key)
    }

    /// The harness for a new chat among `agents` (one machine's installed
    /// harnesses): `preferred` when it is ready, else the one last started
    /// on that machine, else the one last started anywhere, else the first
    /// ready, else the first installed. Pi Durable, which every machine
    /// has, while the machine's harnesses are not known yet.
    static func pick(among agents: [WorkspaceAgent], preferred: RuntimeKind? = nil,
                     lastHere: RuntimeKind?, lastAnywhere: RuntimeKind?) -> RuntimeKind {
        let ordered = agents.sorted { $0.runtimeKind.presentationRank < $1.runtimeKind.presentationRank }
        let ready = ordered.filter { $0.status == .ready || $0.status == .running }.map(\.runtimeKind.runtime)
        for candidate in [preferred, lastHere, lastAnywhere].compactMap({ $0 }) where ready.contains(candidate) {
            return candidate
        }
        return ready.first ?? ordered.first?.runtimeKind.runtime ?? AgentRuntimeKind.defaultAgent.runtime
    }
}

/// A harness in a composer's model menu.
struct ComposerHarness: Identifiable, Equatable {
    enum State: Equatable {
        /// The chat's harness, or the one picked for its next message.
        case selected
        /// Ready: choosing it moves a new chat to it, or picks it for a
        /// started chat's next message, which hands the context to it.
        case available
        /// Installed but not ready, with why ("Signed out"); choosing it opens its settings.
        case unavailable(String)

        var isUnavailable: Bool { if case .unavailable = self { true } else { false } }
    }

    let runtimeKind: AgentRuntimeKind
    let state: State
    var id: String { runtimeKind.rawValue }

    /// The harnesses installed on a machine (`agents`), for a chat with `current`.
    static func list(_ agents: [WorkspaceAgent], current: RuntimeKind?) -> [ComposerHarness] {
        agents.sorted { $0.runtimeKind.presentationRank < $1.runtimeKind.presentationRank }.map { agent in
            let state: State
            if agent.runtimeKind.runtime == current { state = .selected }
            else {
                switch agent.status {
                case .ready, .running: state = .available
                case .needsAuthentication: state = .unavailable("Signed out")
                case .settingUp, .adapterRequired: state = .unavailable("Setting up")
                case .starting: state = .unavailable("Starting")
                case .offline: state = .unavailable("Offline")
                case .failed: state = .unavailable("Unavailable")
                }
            }
            return ComposerHarness(runtimeKind: agent.runtimeKind, state: state)
        }
    }
}

/// What a panel's new chat shows, and what changing it does.
struct NewChatPresentation {
    let draft: NewChatDraft
    /// Its harness, when the UI offers it (a dev instance's stand-in it does not).
    let runtimeKind: AgentRuntimeKind?
    let harnessName: String
    /// What it will start with, and the options its harness last reported.
    let settings: SessionSettings?
    let harnesses: [ComposerHarness]
    /// Its project, and the name it shows; nil without one.
    let projectID: String?
    let projectName: String?
    let projectChoices: [ComposerProject]
    /// The device it runs on, and those it can move to.
    let deviceName: String?
    let devices: [ComposerDevice]
    /// Whether it works in a new worktree; nil when its folder is not in a git repository.
    let worktree: Bool?
    let tools: NewChatTools
    let onSelectProject: (String?) -> Void
    let onSelectDevice: (String) -> Void
    let onSelectWorktree: (Bool) -> Void
    let onSelectHarness: (ComposerHarness) -> Void
    let onChange: (SessionSettingsChange) -> Void
}

extension NewChatPresentation: Equatable {
    /// What it shows. Its actions are not compared: each changes the panel's
    /// new chat as it is when it runs, so an older one does the same.
    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.draft == rhs.draft && lhs.runtimeKind == rhs.runtimeKind && lhs.harnessName == rhs.harnessName
            && lhs.settings == rhs.settings && lhs.harnesses == rhs.harnesses && lhs.projectID == rhs.projectID
            && lhs.projectName == rhs.projectName && lhs.projectChoices == rhs.projectChoices && lhs.deviceName == rhs.deviceName && lhs.devices == rhs.devices
            && lhs.worktree == rhs.worktree
            && lhs.tools.enabled == rhs.tools.enabled
    }
}
