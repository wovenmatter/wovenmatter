import Foundation

/// Links from chat to pages inside Woven Matter (channels point users at Settings with them).
/// Only these exact links are live; any other `wovenmatter:` link stays plain text.
enum WovenAppLink: Equatable, Sendable {
    case accounts, channelProfiles

    init?(_ url: URL) {
        guard url.scheme?.lowercased() == "wovenmatter", url.host?.lowercased() == "settings" else { return nil }
        switch url.path.lowercased() {
        case "/accounts": self = .accounts
        // Channels sent the profiles link under their earlier name too, and may
        // copy it from their history, so it stays live.
        case "/channels/profiles", "/bots/profiles": self = .channelProfiles
        default: return nil
        }
    }
}
