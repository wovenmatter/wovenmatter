import Foundation

/// The sidebar's preferences from earlier releases convert once, keep what the
/// person chose since, and convert to the same thing when run again.
@main
struct ChannelsPreferenceConversionTests {
    static let expanded = "wovenmatter.sidebar.expanded-channel-threads"
    static let collapsed = "wovenmatter.sidebar.collapsed-agent-sections"

    static func convert(_ defaults: UserDefaults) {
        ChannelsPreferenceConversion.convert(defaults, expandedThreadsKey: expanded,
                                             collapsedSectionsKey: collapsed, groupPrefix: "channels:group:")
    }

    static func main() {
        let suite = "test.channels-preferences." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        defaults.set(#"["a","b"]"#, forKey: "wovenmatter.sidebar.expanded-bot-threads")
        defaults.set(#"["bots:group:g1","channels:group:g2","section:projects","bots:group:g2"]"#, forKey: collapsed)
        convert(defaults)
        precondition(defaults.string(forKey: expanded) == #"["a","b"]"#)
        precondition(defaults.object(forKey: "wovenmatter.sidebar.expanded-bot-threads") == nil)
        let converted = #"["channels:group:g1","channels:group:g2","section:projects"]"#
        precondition(defaults.string(forKey: collapsed) == converted)

        // Run again, and after the person changed what is open: nothing moves.
        defaults.set(#"["c"]"#, forKey: expanded)
        convert(defaults)
        precondition(defaults.string(forKey: expanded) == #"["c"]"#)
        precondition(defaults.string(forKey: collapsed) == converted)

        // An earlier key left beside a newer choice is dropped, not copied over it.
        defaults.set(#"["a"]"#, forKey: "wovenmatter.sidebar.expanded-bot-threads")
        convert(defaults)
        precondition(defaults.string(forKey: expanded) == #"["c"]"#)
        precondition(defaults.object(forKey: "wovenmatter.sidebar.expanded-bot-threads") == nil)

        // Nothing saved, or nothing it can read: nothing written.
        let empty = UserDefaults(suiteName: suite + ".empty")!
        defer { empty.removePersistentDomain(forName: suite + ".empty") }
        empty.set("not a list", forKey: collapsed)
        convert(empty)
        precondition(empty.object(forKey: expanded) == nil)
        precondition(empty.string(forKey: collapsed) == "not a list")
        print("Channels preference conversion checks passed")
    }
}
