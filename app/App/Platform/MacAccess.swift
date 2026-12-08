import Foundation

/// This Mac's one-time permission setup (Settings → Permissions & Access). No
/// credentials, paths or timestamps.
struct MacAccessStatus: Codable, Hashable, Sendable {
    enum Item: String, Codable, CaseIterable, Hashable, Sendable {
        case fullDiskAccess, accessibility, screenRecording, automation, microphone

        var displayName: String {
            switch self {
            case .fullDiskAccess: "Full Disk Access"
            case .accessibility: "Accessibility"
            case .screenRecording: "Screen Recording"
            case .automation: "Automation"
            case .microphone: "Microphone"
            }
        }
    }

    enum State: String, Codable, Hashable, Sendable {
        case ready, needsAttention, unknown
    }

    /// Items Computer Use needs.
    static let computerUseRequirements: [Item] = [.accessibility, .screenRecording]

    var items: [Item: State] = [:]

    func state(_ item: Item) -> State { items[item] ?? .unknown }
}
