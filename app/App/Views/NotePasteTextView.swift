import AppKit

/// Keep AppKit's rich paste (including link targets, lists and undo). Its
/// pasteboard reader edits storage directly, bypassing insertText.
class NotePasteTextView: NSTextView {
    private static let noteSource = NSPasteboard.PasteboardType("wovenmatter.note.source")
    private var pasteStart: Int?

    override func writeSelection(to board: NSPasteboard, types: [NSPasteboard.PasteboardType]) -> Bool {
        guard super.writeSelection(to: board, types: types) else { return false }
        // Colors copied between notes are intentional formatting.
        board.addTypes([Self.noteSource], owner: nil)
        board.setData(Data(), forType: Self.noteSource)
        return true
    }

    override func readSelection(from board: NSPasteboard, type: NSPasteboard.PasteboardType) -> Bool {
        guard type != .string, board.types?.contains(Self.noteSource) != true else {
            return super.readSelection(from: board, type: type)
        }
        pasteStart = selectedRange().location
        defer { pasteStart = nil }
        return super.readSelection(from: board, type: type)
    }

    override func didChangeText() {
        // Strip source colors before the delegate saves them as note ink
        // and highlights. White text from a dark page needs both removed.
        if let start = pasteStart, let storage = textStorage {
            let end = selectedRange().location
            if start < end, end <= storage.length {
                let range = NSRange(location: start, length: end - start)
                storage.beginEditing()
                storage.removeAttribute(.backgroundColor, range: range)
                storage.addAttribute(.foregroundColor, value: WovenColors.noteForeground(), range: range)
                storage.endEditing()
                typingAttributes.removeValue(forKey: .backgroundColor)
                typingAttributes[.foregroundColor] = WovenColors.noteForeground()
            }
        }
        super.didChangeText()
    }
}

@MainActor
enum NoteLinkFormatting {
    private static let defaultForegroundHex = WovenColors.documentColorHex(WovenColors.noteForeground())
    private static let breaks = CharacterSet.newlines.union(CharacterSet(charactersIn: "\u{200B}\u{FEFF}"))
    private static let visible = breaks.union(.whitespaces).inverted

    /// Takes the underline and color off links, as pasting from a web page or
    /// Google Docs brings them. The link style draws every link the same, so
    /// they never show on the link itself, but a list item's marker takes its
    /// look from the first character: a list item starting with such a link
    /// gets a colored marker underlined from the margin.
    static func normalize(_ storage: NSTextStorage) -> Bool {
        var styled: [NSRange] = []
        var invisible: [NSRange] = []
        storage.enumerateAttribute(.link, in: NSRange(location: 0, length: storage.length)) { value, range, _ in
            guard value != nil else { return }
            invisible += invisibleLinkRanges(in: storage.string as NSString, range: range)
            storage.enumerateAttributes(in: range) { attributes, run, _ in
                if (attributes[.underlineStyle] as? Int ?? 0) != 0
                    || WovenColors.documentColorHex(attributes[.foregroundColor] as? NSColor) != defaultForegroundHex {
                    styled.append(run)
                }
            }
        }
        for run in styled {
            storage.removeAttribute(.underlineStyle, range: run)
            storage.addAttribute(.foregroundColor, value: WovenColors.noteForeground(.labelColor), range: run)
        }
        for run in invisible {
            storage.removeAttribute(.link, range: run)
            storage.removeAttribute(.backgroundColor, range: run)
        }
        return !styled.isEmpty || !invisible.isEmpty
    }

    /// A linked paragraph break draws a short underline even after the
    /// last letter is deleted. Leave the break itself in place for undo.
    private static func invisibleLinkRanges(in string: NSString, range: NSRange) -> [NSRange] {
        if string.rangeOfCharacter(from: visible, range: range).location == NSNotFound {
            return [range]
        }
        var result: [NSRange] = []
        var remaining = range
        while remaining.length > 0 {
            let match = string.rangeOfCharacter(from: breaks, range: remaining)
            guard match.location != NSNotFound else { break }
            result.append(match)
            remaining = NSRange(location: NSMaxRange(match), length: NSMaxRange(range) - NSMaxRange(match))
        }
        return result
    }
}
