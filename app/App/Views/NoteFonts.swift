import AppKit
import CoreText

/// The fonts a note offers. Inter is the body font. The app carries Inter,
/// Geist, Instrument Serif and Cal Sans; General Sans and Satoshi may not be
/// shipped in an app, so they are offered only where the Mac has them installed.
enum NoteFonts {
    static let defaultFamily = "Inter"
    static let bodySize: CGFloat = 14

    private static let catalog = ["Inter", "Instrument Serif", "General Sans", "Geist", "Satoshi", "Cal Sans"]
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
        _ = registration
        return catalog.filter { NSFontManager.shared.availableMembers(ofFontFamily: $0) != nil }
    }

    /// The regular face of `family`, or of Inter when the note names none or
    /// names one this Mac does not have.
    static func font(family: String?, size: CGFloat = bodySize) -> NSFont {
        _ = registration
        let manager = NSFontManager.shared
        return family.flatMap { manager.font(withFamily: $0, traits: [], weight: 5, size: size) }
            ?? manager.font(withFamily: defaultFamily, traits: [], weight: 5, size: size)
            ?? NSFont.systemFont(ofSize: size)
    }
}
