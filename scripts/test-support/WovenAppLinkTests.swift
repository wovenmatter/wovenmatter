import Foundation

/// The Settings links channels send, the profiles link under the channels'
/// earlier name included, open their pages; nothing else does.
@main
struct WovenAppLinkTests {
    static func link(_ address: String) -> WovenAppLink? { WovenAppLink(URL(string: address)!) }

    static func main() {
        precondition(link("wovenmatter://settings/accounts") == .accounts)
        precondition(link("wovenmatter://settings/channels/profiles") == .channelProfiles)
        precondition(link("wovenmatter://settings/bots/profiles") == .channelProfiles)
        precondition(link("WovenMatter://Settings/Bots/Profiles") == .channelProfiles)
        for address in ["wovenmatter://settings/profiles", "wovenmatter://settings/bots", "wovenmatter://open/bots/profiles",
                        "https://settings/bots/profiles", "wovenmatter://settings/channels/profiles/x"] {
            precondition(link(address) == nil, address)
        }
        print("Woven Matter link checks passed")
    }
}
