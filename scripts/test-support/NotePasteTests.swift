import AppKit

private final class Editor: NotePasteTextView {
    let history = UndoManager()
    override var undoManager: UndoManager? { history }
}

@main
struct NotePasteTests {
    @MainActor static func main() {
        _ = NSApplication.shared
        let view = Editor(usingTextLayoutManager: true)
        view.allowsUndo = true
        view.isRichText = true
        view.importsGraphics = false
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let label = "buildinpublic.com"
        let url = "https://example.com/target"
        board.setString("<a style='color:white;background:black' href='\(url)'>\(label)</a>", forType: .html)
        board.setString(label, forType: .string)
        view.string = "\n"
        view.setSelectedRange(NSRange(location: 0, length: 0))
        view.history.groupsByEvent = false
        view.history.beginUndoGrouping()
        precondition(view.readSelection(from: board))
        view.history.endUndoGrouping()
        view.history.undo()
        precondition(view.string == "\n")
        view.history.redo()
        view.history.groupsByEvent = true
        let storage = view.textStorage!
        precondition(view.string == label + "\n")
        precondition(storage.attribute(.backgroundColor, at: 0, effectiveRange: nil) == nil)
        precondition((storage.attribute(.link, at: 0, effectiveRange: nil) as? URL)?.absoluteString == url)
        _ = NoteLinkFormatting.normalize(storage)
        for _ in label { view.deleteBackward(nil) }
        precondition(view.string == "\n")
        precondition(view.typingAttributes[.backgroundColor] == nil)

        view.insertText("x", replacementRange: view.selectedRange())
        precondition(storage.attribute(.link, at: 0, effectiveRange: nil) == nil)
        precondition(storage.attribute(.underlineStyle, at: 0, effectiveRange: nil) == nil)
        precondition(storage.attribute(.backgroundColor, at: 0, effectiveRange: nil) == nil)

        // A web link can span the paragraph terminator. Delete its
        // visible text from just before the break, as in an existing note.
        let linked = NSAttributedString(string: "a b\u{200B}\n", attributes: [
            .link: URL(string: url)!, .backgroundColor: NSColor.black, .underlineStyle: 1,
        ])
        storage.setAttributedString(linked)
        precondition(NoteLinkFormatting.normalize(storage))
        precondition(storage.attribute(.link, at: 1, effectiveRange: nil) != nil)
        view.setSelectedRange(NSRange(location: 3, length: 0))
        for _ in 0..<3 { view.deleteBackward(nil) }
        precondition(view.string == "\u{200B}\n")
        storage.enumerateAttributes(in: NSRange(location: 0, length: storage.length)) { attributes, _, _ in
            precondition(attributes[.link] == nil && attributes[.underlineStyle] == nil && attributes[.backgroundColor] == nil)
        }

        let source = NSAttributedString(string: "word", attributes: [.backgroundColor: NSColor.yellow, .foregroundColor: NSColor.white])
        board.clearContents()
        board.setData(source.rtf(from: NSRange(location: 0, length: 4), documentAttributes: [:]), forType: .rtf)
        view.string = "xold"
        storage.addAttribute(.backgroundColor, value: NSColor.red, range: NSRange(location: 0, length: 1))
        view.setSelectedRange(NSRange(location: 1, length: 3))
        precondition(view.readSelection(from: board))
        precondition(view.string == "xword")
        precondition(storage.attribute(.backgroundColor, at: 0, effectiveRange: nil) != nil)
        precondition(storage.attribute(.backgroundColor, at: 1, effectiveRange: nil) == nil)
        precondition(WovenColors.documentColorHex(storage.attribute(.foregroundColor, at: 1, effectiveRange: nil) as? NSColor)
            == WovenColors.documentColorHex(WovenColors.noteForeground()))

        view.setSelectedRange(NSRange(location: 0, length: 1))
        precondition(view.writeSelection(to: board, types: view.writablePasteboardTypes))
        view.setSelectedRange(NSRange(location: 5, length: 0))
        precondition(view.readSelection(from: board))
        precondition(storage.attribute(.backgroundColor, at: 5, effectiveRange: nil) != nil)
        print("Note paste tests passed.")
    }
}
