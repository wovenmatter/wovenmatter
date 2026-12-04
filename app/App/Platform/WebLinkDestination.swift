import Foundation

enum WebLinkDestination: String, CaseIterable {
    case inAppBrowser, defaultBrowser

    static let storageKey = "wovenmatter.open-links"
    static let defaultChoice = Self.inAppBrowser

    static var current: Self {
        UserDefaults.standard.string(forKey: storageKey).flatMap(Self.init(rawValue:)) ?? defaultChoice
    }

    static func accepts(_ url: URL) -> Bool {
        url.scheme?.lowercased() == "http" || url.scheme?.lowercased() == "https"
    }

    var title: String {
        switch self {
        case .inAppBrowser: "In-app browser"
        case .defaultBrowser: "Default browser"
        }
    }
}
