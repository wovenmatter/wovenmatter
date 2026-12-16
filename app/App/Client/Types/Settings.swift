import Foundation
import WovenProtocol

/// Names new chats from their first message with the Codex account on this Mac.
/// Without it, a chat keeps the first words of its first message.
struct ConversationTitleGenerationSettings: Hashable, Sendable {
    var isEnabled = ConversationTitles.enabledByDefault
    var model = ConversationTitles.defaultModel
    var thinking = ConversationTitles.defaultThinking
}

/// The models and thinking levels the Codex account offers for titles.
struct TitleGenerationCapabilities: Hashable, Sendable {
    var models: [String]
    var thinkingLevels: [String]
}

/// The theme and sidebar layout, synced so every Mac looks the same.
struct MacSurfaceProfile: Hashable, Sendable {
    var theme: String
    var sidebarStyle: String
}

// MARK: - GitHub

struct GitHubPublicKey: Hashable, Sendable {
    var publicKey: String
    var fingerprint: String
    var type: String
    var comment: String?
}

/// Author and committer on every commit. Blank fields keep each machine's own git settings.
struct GitHubGitIdentity: Hashable, Sendable {
    var name = ""
    var email = ""
}

/// Which places get the key: machines by machine ID, channels by channel ID. A place
/// never switched follows `newPlaces`.
struct GitHubAccess: Hashable, Sendable {
    var newPlaces = true
    var places: [String: Bool] = [:]

    func allows(_ place: String) -> Bool { places[place.lowercased()] ?? newPlaces }
}

/// What Settings → GitHub shows. Neither credential is exposed here.
struct GitHubSettings: Hashable, Sendable {
    var key: GitHubPublicKey?
    var hasToken = false
    var identity = GitHubGitIdentity()
    var access = GitHubAccess()
}

enum GitHubSettingsCommand: Hashable, Sendable {
    case generate
    case importKey(privateKey: String)
    case removeKey
    case setToken(String?)
    case saveIdentity(GitHubGitIdentity)
    case setPlace(String, allowed: Bool)
    /// The places Settings lists keep what they have now.
    case setNewPlaces(Bool, listed: [String])
}

enum GitHubSSHKeys {
    static let openSSHHeader = "-----BEGIN OPENSSH " + "PRIVATE KEY-----"
}
