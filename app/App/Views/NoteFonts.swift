import AppKit
import CoreText

/// The fonts a note offers, by the name the font menu shows. SF Pro, the
/// system font, is the body font. The app carries Inter, Instrument Serif,
/// Geist and Cal Sans; New York, SF Mono, Avenir Next and Georgia come with
/// macOS. General Sans and Satoshi may not be shipped in an app, so they are
/// offered only where the Mac has them installed.
enum NoteFonts {
    static let defaultFamily = "SF Pro"
    static let bodySize: CGFloat = 14

    /// Menu names, in the menu's order.
    private static let catalog = [
        "SF Pro", "Inter", "Instrument Serif", "Geist", "Cal Sans",
        "New York", "SF Mono", "Avenir Next", "Georgia", "General Sans", "Satoshi",
    ]
    /// The hidden family names macOS gives its own fonts.
    private static let systemFamilies = [
        "SF Pro": ".AppleSystemUIFont",
        "New York": ".AppleSystemUIFontSerif",
        "SF Mono": ".AppleSystemUIFontMonospaced",
    ]
    private static let bundled = [
        "Inter", "Inter-Italic", "Geist", "Geist-Italic",
        "InstrumentSerif", "InstrumentSerif-Italic", "CalSans", "CalSans-Italic",
    ]

    private static let registration: Void = {
        for url in bundled.compactMap({ Bundle.main.url(forResource: $0, withExtension: "ttf") }) {
            CTFontManagerRegisterFontsForURL(url as CFURL, .process, nil)
        }
    }()

    /// The families the font menu lists, in the menu's order.
    static var families: [String] {
        catalog.filter { NSFontManager.shared.availableMembers(ofFontFamily: systemFamily($0)) != nil }
    }

    /// The family macOS knows `family` by.
    static func systemFamily(_ family: String) -> String {
        _ = registration
        return systemFamilies[family] ?? family
    }

    /// The menu name of `font`'s family, or nil for SF Pro.
    static func family(of font: NSFont) -> String? {
        guard let family = font.familyName else { return nil }
        let name = systemFamilies.first { $0.value == family }?.key ?? family
        return name == defaultFamily ? nil : name
    }

    /// The regular face of `family`, or of SF Pro when the note names none or
    /// names one this Mac does not have.
    static func font(family: String?, size: CGFloat = bodySize) -> NSFont {
        family.flatMap { NSFontManager.shared.font(withFamily: systemFamily($0), traits: [], weight: 5, size: size) }
            ?? NSFont.systemFont(ofSize: size)
    }
}
