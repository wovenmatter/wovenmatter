import Foundation

/// The sidebar's preferences that earlier releases saved under the channels'
/// earlier name, converted once at launch, before any view reads them: the
/// opened thread lists move to their new key, and collapsed group headings
/// take the new prefix. The only app file that knows the earlier names; it does
/// nothing when there is nothing to convert.
enum ChannelsPreferenceConversion {
    static let earlierExpandedThreadsKey = "wovenmatter.sidebar.expanded-bot-threads"
    static let earlierGroupPrefix = "bots:group:"

    static func convert(_ defaults: UserDefaults, expandedThreadsKey: String,
                        collapsedSectionsKey: String, groupPrefix: String) {
        if let earlier = defaults.object(forKey: earlierExpandedThreadsKey) {
            if defaults.object(forKey: expandedThreadsKey) == nil {
                defaults.set(earlier, forKey: expandedThreadsKey)
            }
            defaults.removeObject(forKey: earlierExpandedThreadsKey)
        }
        guard let raw = defaults.string(forKey: collapsedSectionsKey),
              let data = raw.data(using: .utf8),
              let keys = try? JSONDecoder().decode([String].self, from: data),
              keys.contains(where: { $0.hasPrefix(earlierGroupPrefix) }) else { return }
        let converted = Set(keys.map { key in
            key.hasPrefix(earlierGroupPrefix) ? groupPrefix + key.dropFirst(earlierGroupPrefix.count) : key
        })
        guard let encoded = try? JSONEncoder().encode(converted.sorted()),
              let text = String(data: encoded, encoding: .utf8) else { return }
        defaults.set(text, forKey: collapsedSectionsKey)
    }
}
