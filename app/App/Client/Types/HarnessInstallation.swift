import Foundation
import WovenProtocol

/// Who owns a piece of software on a machine, as Settings names it.
enum HarnessOwner: Hashable, Sendable {
    /// Woven Matter's own: Pi Durable, channels and the connectors.
    case woven
    /// The person's own CLI, by what installed it: "its own installer", "Homebrew", "npm".
    case person(installedWith: String?)

    init(_ installation: RuntimeInstallation?) {
        switch installation?.owner {
        case .vendor?: self = .person(installedWith: "its own installer")
        case .homebrew?: self = .person(installedWith: "Homebrew")
        case .npm?: self = .person(installedWith: "npm")
        default: self = .person(installedWith: nil)
        }
    }
}

/// One part of a harness on one machine: the CLI, its connector, or a bundled piece.
struct HarnessComponent: Identifiable, Hashable, Sendable {
    let id: String
    var displayName: String
    var owner: HarnessOwner
    var path: String?
    var installedVersion: String?
    /// The version an update would bring, when one is available.
    var updateVersion: String?
    var isInstalled: Bool

    /// "Codex CLI is yours, installed with Homebrew at /opt/homebrew/bin/codex."
    var ownership: String {
        switch owner {
        case .woven: "\(displayName) is managed by Woven Matter."
        case .person(let installer):
            "\(displayName) is yours" + (installer.map { ", installed with \($0)" } ?? "") + (path.map { " at \($0)" } ?? "") + "."
        }
    }
}

/// What a machine's server reports about one harness installed there.
struct HarnessInstallation: Identifiable, Hashable, Sendable {
    enum State: Hashable, Sendable {
        case ready
        case notInstalled
        /// The CLI is here and a server of an earlier release is installing its ACP adapter.
        case settingUp
        /// The CLI is here but its ACP adapter, which comes with Woven Matter, is not, so no session can start.
        case adapterRequired
        case signInRequired
        case unavailable
        case failed

        var displayName: String {
            switch self {
            case .ready: "Ready"
            case .notInstalled: "Not installed"
            case .settingUp: "Setting up"
            case .adapterRequired: "Adapter required"
            case .signInRequired: "Sign-in required"
            case .unavailable: "Unavailable"
            case .failed: "Failed"
            }
        }
    }

    var id: AgentRuntimeKind { runtimeKind }
    let runtimeKind: AgentRuntimeKind
    var state: State
    var components: [HarnessComponent]
    var isInstalled: Bool
    /// The person's CLI there: what owns it and how it is updated. Nil for Pi
    /// Durable, without the CLI, and from a server that does not say.
    var installation: RuntimeInstallation?
    /// What the CLI lacks that Woven Matter needs.
    var incompatible: String?
    /// The server there is of a release that can't be asked for just an install, or just this update.
    var needsWovenUpdate = false
    var versionCheck: UpdateCheck
    /// Install or update attempts that failed in a row.
    var failureCount: Int
    /// Text to paste into an agent when repeated attempts fail.
    var diagnostic: String?

    var updateAvailable: Bool { versionCheck == .available }

    /// The CLI is installed but its ACP adapter is not (yet).
    var needsAdapter: Bool { state == .settingUp || state == .adapterRequired }

    /// The version of the harness people know, for "Installed · 1.2.3".
    var installedVersion: String? {
        components.first(where: { $0.displayName.hasSuffix(" CLI") })?.installedVersion
            ?? components.first?.installedVersion
    }

    /// Woven Matter asks an earlier release's server for neither an install nor an update: that one may
    /// update whatever CLI it finds, with whatever tool.
    static func updateWovenFirst(_ kind: AgentRuntimeKind) -> String {
        "Update Woven Matter on that machine first. The release there can't install or update \(kind.displayName) safely."
    }

    /// Whose each installed part is, one line each.
    var ownership: [String] { components.filter(\.isInstalled).map(\.ownership) }

    /// How to update it by hand, when Woven Matter can't or can't tell that there is an update.
    var manualUpdate: String? {
        if needsWovenUpdate { return Self.updateWovenFirst(runtimeKind) }
        guard let installation else { return nil }
        if let guidance = installation.guidance { return guidance }
        guard versionCheck == .unavailable, let command = installation.command else { return nil }
        return "To update it yourself, run: \(command)"
    }

    /// The same command elsewhere on that machine, which sessions don't run.
    var otherInstallations: String? {
        guard let others = installation?.others, !others.isEmpty else { return nil }
        return "Woven Matter runs this one. There is another at \(others.joined(separator: " and "))."
    }

    var summary: String {
        components.map { component in
            let installed = component.isInstalled ? component.installedVersion.map { " \($0)" } ?? "" : " missing"
            return "\(component.displayName)\(installed)" + (component.updateVersion.map { " → \($0)" } ?? "")
        }.joined(separator: " · ")
    }
}

/// An install or update running on a machine.
enum HarnessOperation: Hashable, Sendable {
    case install
    case update
}

/// A harness's own sign-in on one machine, or a Pi Durable provider account. The harness
/// keeps its credentials; the server only reports whether it has them.
struct AgentSignInStatus: Identifiable, Hashable, Sendable {
    enum State: Hashable, Sendable {
        case verified
        case credentialsPresent
        case signInRequired
        case notInstalled
        /// The CLI is here without its ACP adapter: no sign-in is shown until it can run.
        case settingUp
        case adapterRequired
        case notChecked
        case checkFailed
    }

    struct Account: Hashable, Sendable {
        var method: String
        var name: String?
        /// OpenCode keeps several keys and removes them one at a time, by this.
        var credential: String?
        var isRemovable: Bool { credential != nil }
    }

    let id: String
    var name: String
    var state: State
    var detail: String
    var accounts: [Account] = []

    var hasCredentials: Bool { state == .verified || state == .credentialsPresent }
    var needsAdapter: Bool { state == .settingUp || state == .adapterRequired }

    var label: String {
        switch state {
        case .verified: "Signed in"
        case .credentialsPresent: "Credentials present"
        case .signInRequired: "Sign-in required"
        case .notInstalled: "Not installed"
        case .settingUp: "Setting up"
        case .adapterRequired: "Adapter required"
        case .notChecked: "Not checked"
        case .checkFailed: "Could not check"
        }
    }
}

/// One way to sign in to a harness. The server runs the harness's own command for it.
struct HarnessSignInMethod: Identifiable, Hashable, Sendable {
    /// What the person types into the sign-in.
    enum Input: Hashable, Sendable {
        case none
        /// A code shown on the sign-in page, sent while the sign-in waits.
        case codeFromPage(label: String)
        /// A key entered before the sign-in starts.
        case keyBeforeStart(label: String)
    }

    let id: String
    let title: String
    var input: Input = .none
}

/// The sign-ins each harness offers. OpenCode adds keys with its own picker in Terminal.
enum HarnessSignInFlow {
    typealias Method = HarnessSignInMethod

    static func methods(_ kind: AgentRuntimeKind) -> [Method] {
        switch kind {
        case .codex:
            [.init(id: "chatgpt", title: "Sign in with ChatGPT"),
             .init(id: "openai-api-key", title: "Use an OpenAI API key", input: .keyBeforeStart(label: "OpenAI API key"))]
        case .claudeCode:
            [.init(id: "claude-account", title: "Sign in with Claude",
                   input: .codeFromPage(label: "Code from the Claude sign-in page")),
             .init(id: "anthropic-console", title: "Sign in with Anthropic Console",
                   input: .codeFromPage(label: "Code from the Anthropic sign-in page"))]
        case .grokBuild:
            [.init(id: "grok-account", title: "Sign in with Grok")]
        case .defaultAgent, .opencode:
            []
        }
    }
}

/// One sign-in running on a machine's server: the link and code the harness printed.
struct HarnessSignInSession: Hashable, Sendable {
    enum State: Hashable, Sendable { case starting, waiting, succeeded, failed, cancelled }

    let runtimeKind: AgentRuntimeKind
    let method: HarnessSignInMethod
    var state: State = .starting
    var url: URL?
    var code: String?
    var error: String?
    var sentCode = false
    /// While no link has appeared, the command's last lines.
    var outputTail: String?
    var notice: String?

    var isActive: Bool { state == .starting || state == .waiting }

    var acceptsCode: Bool {
        if case .codeFromPage = method.input { return true }
        return false
    }

    var codeLabel: String {
        if case .codeFromPage(let label) = method.input { return label }
        return "Authorization code"
    }

    var message: String {
        switch state {
        case .starting: "Preparing sign-in…"
        case .waiting:
            if case .keyBeforeStart = method.input { "Saving your key…" }
            else if url != nil && code != nil { "Open the sign-in page and enter the one-time code." }
            else if url != nil { "Finish signing in to \(runtimeKind.displayName) in your browser." }
            else { "Preparing sign-in…" }
        case .succeeded: "Signed in to \(runtimeKind.displayName)."
        case .failed: error ?? "Sign-in didn't finish. Try again."
        case .cancelled: "Sign-in cancelled."
        }
    }
}
