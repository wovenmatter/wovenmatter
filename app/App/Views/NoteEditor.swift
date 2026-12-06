import AppKit
import Observation
import SwiftUI
import WovenProtocol

private extension NSAttributedString.Key {
    static let noteBlockID = Self("wovenmatter.note.block-id")
    static let noteBlockStyle = Self("wovenmatter.note.block-style")
    static let noteTableID = Self("wovenmatter.note.table-id")
    static let noteRowID = Self("wovenmatter.note.row-id")
    static let noteColumnID = Self("wovenmatter.note.column-id")
    static let noteCellID = Self("wovenmatter.note.cell-id")
    static let noteDatabaseLink = Self("wovenmatter.note.database-link")
    static let noteDatabaseValueID = Self("wovenmatter.note.database-value-id")
    static let notePageItem = Self("wovenmatter.note.page-item")
    static let notePageItemID = Self("wovenmatter.note.page-item-id")
    static let noteTableDefinition = Self("wovenmatter.note.table-definition")
}

struct NoteTextStatistics: Equatable {
    let words: Int
    let characters: Int

    init(document: NoteDocument) {
        let text = document.plainText
        var words = 0
        text.enumerateSubstrings(in: text.startIndex..<text.endIndex,
                                 options: [.byWords, .substringNotRequired]) { _, _, _, _ in
            words += 1
        }
        self.words = words
        characters = text.count
    }
}

@MainActor
@Observable
final class NoteEditorController {
    @ObservationIgnored weak var textView: NSTextView?
    @ObservationIgnored weak var boundDictationEditor: DictationEditor?
    @ObservationIgnored private var document = NoteDocument()
    @ObservationIgnored private var onChange: ((NoteDocument) -> Void)?
    @ObservationIgnored private var documentText: NSAttributedString?
    @ObservationIgnored private var undoObservers: [NSObjectProtocol] = []
    private(set) var canUndo = false
    private(set) var canRedo = false
    /// The font where the selection starts, or the caret's typing font.
    private(set) var selectionFontFamily = NoteFonts.defaultFamily
    private(set) var selectionFontSize = Double(NoteFonts.bodySize)

    isolated deinit {
        for observer in undoObservers { NotificationCenter.default.removeObserver(observer) }
    }

    func bind(
        textView: NSTextView,
        document: NoteDocument,
        onChange: @escaping (NoteDocument) -> Void
    ) {
        if self.textView !== textView {
            removeUndoObservers()
            self.textView = textView
            if let manager = textView.undoManager {
                for name in [Notification.Name.NSUndoManagerDidCloseUndoGroup,
                             Notification.Name.NSUndoManagerDidUndoChange,
                             Notification.Name.NSUndoManagerDidRedoChange,
                             Notification.Name.NSUndoManagerCheckpoint] {
                    undoObservers.append(NotificationCenter.default.addObserver(
                        forName: name, object: manager, queue: .main
                    ) { [weak self] _ in
                        MainActor.assumeIsolated {
                            if name == .NSUndoManagerDidUndoChange || name == .NSUndoManagerDidRedoChange {
                                self?.didUndoOrRedo()
                            } else {
                                self?.refreshUndoState()
                            }
                        }
                    })
                }
            }
        }
        self.document = document
        documentText = NSAttributedString(attributedString: textView.attributedString())
        self.onChange = onChange
        refreshUndoState()
        refreshSelectionFont()
    }

    func unbind(_ textView: NSTextView) {
        guard self.textView === textView else { return }
        removeUndoObservers()
        if let manager = textView.undoManager {
            if (textView as? NoteTextView)?.sharedUndoManager === manager {
                // Page flows share one history. Closing one flow, such as by
                // collapsing its section, keeps the other flows' undo.
                manager.removeAllActions(withTarget: textView)
                textView.textStorage.map { manager.removeAllActions(withTarget: $0) }
                manager.removeAllActions(withTarget: self)
            } else {
                manager.removeAllActions()
            }
        }
        self.textView = nil
        documentText = nil
        onChange = nil
        refreshUndoState()
    }

    private func removeUndoObservers() {
        for observer in undoObservers { NotificationCenter.default.removeObserver(observer) }
        undoObservers.removeAll()
    }

    func refreshUndoState() {
        canUndo = textView?.isEditable == true && textView?.undoManager?.canUndo == true
        canRedo = textView?.isEditable == true && textView?.undoManager?.canRedo == true
    }

    func refreshSelectionFont() {
        guard let textView, let storage = textView.textStorage else { return }
        let range = textView.selectedRange()
        let font = (range.length > 0 && range.location < storage.length
            ? storage.attribute(.font, at: range.location, effectiveRange: nil)
            : textView.typingAttributes[.font]) as? NSFont ?? NoteFonts.font(family: nil)
        let family = font.familyName ?? NoteFonts.defaultFamily
        if selectionFontFamily != family { selectionFontFamily = family }
        if selectionFontSize != Double(font.pointSize) { selectionFontSize = Double(font.pointSize) }
    }

    private func didUndoOrRedo() {
        // Native undo can restore text storage before its text-change delegate
        // notification arrives. Publish the restored content for saving/counts,
        // including undo invoked through the standard Edit menu or keyboard.
        // Compare with the actual synchronized storage. Rendering a fresh copy
        // creates different native list objects, even for an unchanged snapshot.
        if let textView,
           documentText.map({ !textView.attributedString().isEqual(to: $0) }) ?? true {
            if let storage = textView.textStorage {
                NoteAttributedDocument.normalizeParagraphs(storage, renewsDuplicateIDs: document.kind != .canvas)
            }
            let updated = NoteAttributedDocument.parse(textView.attributedString(), basedOn: document)
            if updated != document {
                document = updated
                onChange?(updated)
            }
        }
        refreshUndoState()
    }

    func undo() {
        guard let textView, textView.isEditable, let manager = textView.undoManager,
              manager.canUndo else { return }
        textView.window?.makeFirstResponder(textView)
        textView.breakUndoCoalescing()
        manager.undo()
        refreshUndoState()
    }

    func redo() {
        guard let textView, textView.isEditable, let manager = textView.undoManager,
              manager.canRedo else { return }
        textView.window?.makeFirstResponder(textView)
        textView.breakUndoCoalescing()
        manager.redo()
        refreshUndoState()
    }

    func adopt(_ document: NoteDocument) {
        self.document = document
        documentText = textView.map { NSAttributedString(attributedString: $0.attributedString()) }
        refreshUndoState()
    }

    func toggleBold() { toggleFontTrait(.boldFontMask) }
    func toggleItalic() { toggleFontTrait(.italicFontMask) }
    func toggleUnderline() { textView?.underline(nil) }

    var selectedBlockID: String? {
        guard let textView, let storage = textView.textStorage, storage.length > 0 else { return nil }
        let attributes = storage.attributes(at: min(textView.selectedRange().location, storage.length - 1), effectiveRange: nil)
        return attributes[.noteBlockID] as? String ?? attributes[.noteTableID] as? String
    }

    func focus(blockID: String? = nil, atEnd: Bool = false) {
        guard let textView else { return }
        textView.window?.makeFirstResponder(textView)
        if let blockID, let storage = textView.textStorage {
            var target: NSRange?
            storage.enumerateAttributes(in: NSRange(location: 0, length: storage.length)) { attributes, range, stop in
                if (attributes[.noteBlockID] as? String ?? attributes[.noteTableID] as? String) == blockID {
                    if let previous = target { target = NSUnionRange(previous, range) } else { target = range }
                } else if target != nil { stop.pointee = true }
            }
            if let target {
                let location = atEnd ? max(target.location, NSMaxRange(target) - 1) : target.location
                textView.setSelectedRange(NSRange(location: location, length: 0))
                textView.scrollRangeToVisible(textView.selectedRange())
                return
            }
        }
        if atEnd { textView.setSelectedRange(NSRange(location: max(0, textView.string.utf16.count - 1), length: 0)) }
    }

    /// Puts the cursor at the start of the note's first line, as Return in the title does.
    func focusStart() {
        guard let textView else { return }
        textView.window?.makeFirstResponder(textView)
        textView.setSelectedRange(NSRange(location: 0, length: 0))
        textView.scrollRangeToVisible(textView.selectedRange())
    }

    func setFontFamily(_ family: String) {
        applyFont { font in
            NSFontManager.shared.convert(font, toFamily: family)
        }
    }

    func setFontSize(_ size: Double) {
        applyFont { font in
            NSFontManager.shared.convert(font, toSize: size)
        }
    }

    func setParagraphStyle(_ style: NoteParagraphStyle, blockID: String? = nil) {
        guard let textView, textView.isEditable, let storage = textView.textStorage else { return }
        performEdit(action: "Paragraph Style") {
            let selection = editableRange(in: textView)
            var range = paragraphRange(in: textView)
            // Table cells hold text only; a cell has no list or heading style.
            var inTable = false
            if range.length > 0 {
                storage.enumerateAttribute(.noteTableID, in: range) { value, _, stop in
                    if value != nil { inTable = true; stop.pointee = true }
                }
            } else {
                inTable = textView.typingAttributes[.noteTableID] != nil
            }
            guard !inTable else { return }
            let paragraph = paragraphStyle(for: style, list: adjacentList(for: style, range: range, in: storage))
            guard textView.shouldChangeText(in: range, replacementString: range.length == 0 ? "\n" : nil) else { return }
            // Heading text is drawn large and bold by its style; leaving a
            // heading returns that text to the body's size and weight.
            var formerHeadings: [NSRange] = []
            if style.headingSize == nil, range.length > 0 {
                storage.enumerateAttribute(.noteBlockStyle, in: range) { value, subrange, _ in
                    if (value as? String).flatMap(NoteParagraphStyle.init(rawValue:))?.headingSize != nil {
                        formerHeadings.append(subrange)
                    }
                }
            }
            storage.beginEditing()
            // An attributed newline gives an empty item a paragraph of its own,
            // including when the caret is past the document's final newline.
            if range.length == 0 {
                var attributes = textView.typingAttributes
                for key in [NSAttributedString.Key.noteTableID, .noteRowID, .noteColumnID, .noteCellID, .noteTableDefinition] {
                    attributes.removeValue(forKey: key)
                }
                attributes[.noteBlockID] = UUID().uuidString.lowercased()
                storage.replaceCharacters(in: range, with: NSAttributedString(string: "\n", attributes: attributes))
                range.length = 1
            }
            if let blockID { storage.addAttribute(.noteBlockID, value: blockID, range: range) }
            if style.isList, let top = paragraph.textLists.first {
                // List items keep their depth and parents when the list changes
                // kind: each item's own list is replaced by one of the new kind,
                // shared by the selected items that shared the old one, and its
                // children follow. Other paragraphs join the top-level list.
                let string = storage.string as NSString
                var replaced: [ObjectIdentifier: NSTextList] = [:]
                var retained: [NSTextList] = []
                var lastDepth = 0
                var location = range.location
                while location < NSMaxRange(range) {
                    let item = string.paragraphRange(for: NSRange(location: location, length: 0))
                    location = NSMaxRange(item)
                    let wasList = (storage.attribute(.noteBlockStyle, at: item.location, effectiveRange: nil) as? String)
                        .flatMap(NoteParagraphStyle.init(rawValue:))?.isList == true
                    let old = wasList ? (storage.attribute(.paragraphStyle, at: item.location, effectiveRange: nil) as? NSParagraphStyle)?.textLists ?? [] : []
                    lastDepth = old.count
                    guard let own = old.last else {
                        storage.addAttribute(.paragraphStyle, value: paragraphStyle(for: style, lists: [top]), range: item)
                        continue
                    }
                    let parents = old.dropLast().map { replaced[ObjectIdentifier($0)] ?? $0 }
                    let mine = replaced[ObjectIdentifier(own)] ?? (old.count == 1 ? top : NSTextList(style: style, depth: old.count - 1))
                    replaced[ObjectIdentifier(own)] = mine
                    retained.append(own)
                    storage.addAttribute(.paragraphStyle, value: paragraphStyle(for: style, lists: parents + [mine]), range: item)
                }
                storage.addAttribute(.noteBlockStyle, value: style.rawValue, range: range)
                // A converted paragraph can bridge two previously separate lists.
                // Share one top-level list across the contiguous style run so
                // numbering matches the saved document before it is reopened;
                // a list with its own marker or starting number stays separate.
                var listRange = range
                _ = storage.attribute(
                    .noteBlockStyle, at: range.location,
                    longestEffectiveRange: &listRange,
                    in: NSRange(location: 0, length: storage.length)
                )
                storage.enumerateAttribute(.paragraphStyle, in: listRange) { value, subrange, _ in
                    guard let existing = value as? NSParagraphStyle, !existing.textLists.isEmpty else { return }
                    var lists = existing.textLists.withParents(replaced)
                    if lists[0] !== top, lists[0].continues(top) {
                        lists[0] = top
                    }
                    guard !lists.isSameLists(as: existing.textLists), let joined = existing.mutableCopy() as? NSMutableParagraphStyle else { return }
                    joined.textLists = lists
                    storage.addAttribute(.paragraphStyle, value: joined, range: subrange)
                }
                // Children of the last changed item follow it, whatever their
                // own kind, to the end of its subtree. Siblings keep their lists.
                var after = NSMaxRange(range)
                while lastDepth > 0, after < storage.length,
                      let existing = storage.attribute(.paragraphStyle, at: after, effectiveRange: nil) as? NSParagraphStyle,
                      existing.textLists.count > lastDepth, storage.attribute(.noteTableID, at: after, effectiveRange: nil) == nil {
                    let item = string.paragraphRange(for: NSRange(location: after, length: 0))
                    let lists = existing.textLists.withParents(replaced)
                    if !lists.isSameLists(as: existing.textLists), let joined = existing.mutableCopy() as? NSMutableParagraphStyle {
                        joined.textLists = lists
                        storage.addAttribute(.paragraphStyle, value: joined, range: item)
                    }
                    after = NSMaxRange(item)
                }
                _ = retained
            } else {
                storage.addAttribute(.noteBlockStyle, value: style.rawValue, range: range)
                storage.addAttribute(.paragraphStyle, value: paragraph, range: range)
            }
            if let headingSize = style.headingSize {
                storage.enumerateAttribute(.font, in: range) { value, subrange, _ in
                    let font = (value as? NSFont) ?? NoteFonts.font(family: nil)
                    let resized = NSFontManager.shared.convert(font, toSize: headingSize)
                    let bold = NSFontManager.shared.convert(resized, toHaveTrait: .boldFontMask)
                    storage.addAttribute(.font, value: bold, range: subrange)
                }
            }
            for heading in formerHeadings {
                storage.enumerateAttribute(.font, in: heading) { value, subrange, _ in
                    storage.addAttribute(.font, value: bodyFont(from: value as? NSFont), range: subrange)
                }
            }
            storage.endEditing()
            textView.setSelectedRange(selection)
            textView.window?.makeFirstResponder(textView)
            textView.typingAttributes[.noteBlockID] = storage.attribute(.noteBlockID, at: range.location, effectiveRange: nil)
            textView.typingAttributes[.noteBlockStyle] = style.rawValue
            textView.typingAttributes[.paragraphStyle] = storage.attribute(.paragraphStyle, at: range.location, effectiveRange: nil) ?? paragraph
            if range.location < storage.length {
                textView.typingAttributes[.font] = storage.attribute(.font, at: range.location, effectiveRange: nil)
            }
            textView.didChangeText()
        }
    }

    /// The toolbar's list choice: the selected paragraphs become that list,
    /// or return to body text when they all already are one, as in Word.
    func toggleList(_ style: NoteParagraphStyle) {
        guard let textView, let storage = textView.textStorage else { return }
        let range = paragraphRange(in: textView)
        var allMatch = range.length > 0 || textView.typingAttributes[.noteBlockStyle] as? String == style.rawValue
        if range.length > 0 {
            storage.enumerateAttribute(.noteBlockStyle, in: range) { value, _, stop in
                if value as? String != style.rawValue { allMatch = false; stop.pointee = true }
            }
        }
        setParagraphStyle(allMatch ? .paragraph : style)
    }

    /// Indents (`by: 1`) or outdents (`by: -1`) the selected list items. A
    /// top-level item never outdents past its list; Backspace ends it instead.
    func changeListDepth(by delta: Int) {
        guard let textView, textView.isEditable, let storage = textView.textStorage, storage.length > 0 else { return }
        performEdit(action: delta > 0 ? "Indent" : "Outdent") {
            let selection = editableRange(in: textView)
            let range = paragraphRange(in: textView)
            let string = storage.string as NSString
            guard range.location < storage.length, textView.shouldChangeText(in: range, replacementString: nil) else { return }
            func listDepth(at location: Int) -> Int {
                guard location >= 0, location < storage.length,
                      storage.attribute(.noteTableID, at: location, effectiveRange: nil) == nil,
                      (storage.attribute(.noteBlockStyle, at: location, effectiveRange: nil) as? String)
                        .flatMap(NoteParagraphStyle.init(rawValue:))?.isList == true,
                      let lists = (storage.attribute(.paragraphStyle, at: location, effectiveRange: nil) as? NSParagraphStyle)?.textLists,
                      !lists.isEmpty else { return -1 }
                return lists.count - 1
            }
            // An item goes at most one level deeper than the item above it.
            var previousDepth = listDepth(at: range.location - 1)
            var location = range.location
            storage.beginEditing()
            repeat {
                let paragraph = string.paragraphRange(for: NSRange(location: location, length: 0))
                let attributes = storage.attributes(at: paragraph.location, effectiveRange: nil)
                let depth = listDepth(at: paragraph.location)
                if depth >= 0, let style = (attributes[.noteBlockStyle] as? String).flatMap(NoteParagraphStyle.init(rawValue:)),
                   let current = attributes[.paragraphStyle] as? NSParagraphStyle {
                    var lists = current.textLists
                    if delta > 0, depth + 1 <= previousDepth + 1, lists.count < 8 {
                        lists.append(siblingList(depth: lists.count, parents: lists, around: paragraph, in: storage)
                            ?? NSTextList(style: style, depth: lists.count))
                    } else if delta < 0, lists.count > 1 {
                        lists.removeLast()
                    }
                    if !lists.isSameLists(as: current.textLists) {
                        storage.addAttribute(.paragraphStyle, value: paragraphStyle(for: style, lists: lists), range: paragraph)
                    }
                    previousDepth = lists.count - 1
                } else {
                    previousDepth = -1
                }
                location = NSMaxRange(paragraph)
            } while location < NSMaxRange(range)
            storage.endEditing()
            textView.setSelectedRange(selection)
            if let style = storage.attribute(.paragraphStyle, at: min(selection.location, storage.length - 1), effectiveRange: nil) {
                textView.typingAttributes[.paragraphStyle] = style
            }
            textView.didChangeText()
        }
    }

    /// The list an indented item joins: the one its nearest earlier or later
    /// sibling at that depth already belongs to, under the same parents.
    private func siblingList(depth: Int, parents: [NSTextList], around paragraph: NSRange, in storage: NSTextStorage) -> NSTextList? {
        let string = storage.string as NSString
        func lists(at location: Int) -> [NSTextList]? {
            guard location >= 0, location < storage.length,
                  storage.attribute(.noteTableID, at: location, effectiveRange: nil) == nil,
                  let style = storage.attribute(.paragraphStyle, at: location, effectiveRange: nil) as? NSParagraphStyle,
                  !style.textLists.isEmpty else { return nil }
            return style.textLists
        }
        func sibling(_ candidate: [NSTextList]) -> NSTextList?? {
            // A deeper item is skipped, a shallower or unrelated one ends the search.
            guard candidate.count > depth else { return .some(nil) }
            guard zip(candidate, parents).allSatisfy({ $0 === $1 }) else { return .some(nil) }
            return candidate.count == depth + 1 ? .some(candidate[depth]) : nil
        }
        var location = paragraph.location - 1
        while let candidate = lists(at: location) {
            if let found = sibling(candidate) { if let found { return found }; break }
            location = string.paragraphRange(for: NSRange(location: location, length: 0)).location - 1
        }
        location = NSMaxRange(paragraph)
        while let candidate = lists(at: location) {
            if let found = sibling(candidate) { return found }
            location = NSMaxRange(string.paragraphRange(for: NSRange(location: location, length: 0)))
        }
        return nil
    }

    private func adjacentList(for style: NoteParagraphStyle, range: NSRange, in storage: NSTextStorage) -> NSTextList? {
        guard style.isList else { return nil }
        for location in [range.location, range.location - 1, NSMaxRange(range)] where location >= 0 && location < storage.length {
            let attributes = storage.attributes(at: location, effectiveRange: nil)
            if attributes[.noteBlockStyle] as? String == style.rawValue,
               let list = (attributes[.paragraphStyle] as? NSParagraphStyle)?.textLists.first {
                return list
            }
        }
        return nil
    }

    // Keep structural list edits and their typing state together in undo/redo.
    // Native text insertion alone does not restore the custom block attributes.
    fileprivate func performEdit(action: String, _ edit: () -> Void) {
        guard let textView, let storage = textView.textStorage else { return }
        let previous = NSAttributedString(attributedString: storage)
        let selection = textView.selectedRange()
        let typing = textView.typingAttributes
        let undo = textView.undoManager
        // Typing on either side stays its own undo step: a snapshot must never
        // be grouped with native typing whose ranges it would invalidate.
        textView.breakUndoCoalescing()
        undo?.disableUndoRegistration()
        edit()
        undo?.enableUndoRegistration()
        textView.breakUndoCoalescing()
        guard !storage.isEqual(to: previous) else { return }
        undo?.registerUndo(withTarget: self) { controller in
            controller.performEdit(action: action) {
                guard let textView = controller.textView else { return }
                textView.textStorage?.setAttributedString(previous)
                textView.setSelectedRange(selection)
                textView.typingAttributes = typing
                textView.didChangeText()
            }
        }
        undo?.setActionName(action)
        refreshUndoState()
    }

    func toggleHighlight(_ color: NSColor) {
        guard let textView, let storage = textView.textStorage else { return }
        let range = editableRange(in: textView)
        if range.length == 0 {
            let isHighlighted = textView.typingAttributes[.backgroundColor] != nil
            applyAttribute(.backgroundColor, value: isHighlighted ? nil : WovenColors.noteBackground(color))
            return
        }

        var isFullyHighlighted = true
        storage.enumerateAttribute(.backgroundColor, in: range) { value, _, stop in
            guard value == nil else { return }
            isFullyHighlighted = false
            stop.pointee = true
        }
        applyAttribute(.backgroundColor, value: isFullyHighlighted ? nil : WovenColors.noteBackground(color))
    }

    func recolorSelectedHighlights(_ color: NSColor) {
        guard let textView, let storage = textView.textStorage else { return }
        let range = editableRange(in: textView)
        guard range.length > 0 else { return }

        var highlightedRanges: [NSRange] = []
        storage.enumerateAttribute(.backgroundColor, in: range) { value, subrange, _ in
            if value != nil { highlightedRanges.append(subrange) }
        }
        guard !highlightedRanges.isEmpty,
              textView.shouldChangeText(in: range, replacementString: nil) else { return }
        storage.beginEditing()
        for highlightedRange in highlightedRanges {
            storage.addAttribute(.backgroundColor, value: WovenColors.noteBackground(color), range: highlightedRange)
        }
        storage.endEditing()
        textView.didChangeText()
    }

    func setLink(_ value: String?) {
        let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines)
        applyAttribute(.link, value: trimmed.flatMap(URL.init(string:)))
    }

    func insertTable(rows: Int = 3, columns: Int = 3) {
        let table = NoteTableBlock(rows: rows, columns: columns, headerRow: true)
        var updated = document
        let selectedID = selectedStringAttribute(.noteBlockID)
        let insertion = selectedID.flatMap { id in
            updated.blocks.firstIndex { $0.id == id }.map { $0 + 1 }
        } ?? updated.blocks.endIndex
        updated.blocks.insert(.table(table), at: insertion)
        replaceDocument(updated, selecting: table.rows[0].cells[0].id, action: "Insert Table")
    }

    func addTableRow() {
        mutateSelectedTable(action: "Add Table Row") { table, rowID, _ in
            let index = rowID.flatMap { id in table.rows.firstIndex { $0.id == id } }
                .map { $0 + 1 } ?? table.rows.count
            table.rows.insert(NoteTableRow(cellCount: table.columns.count), at: index)
        }
    }

    func removeTableRow() {
        mutateSelectedTable(action: "Remove Table Row") { table, rowID, _ in
            guard table.rows.count > 1,
                  let rowID,
                  let index = table.rows.firstIndex(where: { $0.id == rowID }) else { return }
            table.rows.remove(at: index)
            table.headerRowCount = min(table.headerRowCount, table.rows.count)
        }
    }

    func addTableColumn() {
        mutateSelectedTable(action: "Add Table Column") { table, _, columnID in
            let index = columnID.flatMap { id in table.columns.firstIndex { $0.id == id } }
                .map { $0 + 1 } ?? table.columns.count
            table.columns.insert(NoteTableColumn(), at: index)
            for rowIndex in table.rows.indices {
                table.rows[rowIndex].cells.insert(NoteTableCell(), at: index)
            }
        }
    }

    func removeTableColumn() {
        mutateSelectedTable(action: "Remove Table Column") { table, _, columnID in
            guard table.columns.count > 1,
                  let columnID,
                  let index = table.columns.firstIndex(where: { $0.id == columnID }) else { return }
            table.columns.remove(at: index)
            for rowIndex in table.rows.indices {
                table.rows[rowIndex].cells.remove(at: index)
            }
        }
    }

    func deleteTable() {
        guard let tableID = selectedStringAttribute(.noteTableID) else { return }
        var updated = document
        updated.blocks.removeAll { block in
            guard case .table(let table) = block else { return false }
            return table.id == tableID
        }
        replaceDocument(updated, action: "Delete Table")
    }

    private func applyFont(_ transform: (NSFont) -> NSFont) {
        guard let textView, let storage = textView.textStorage else { return }
        let range = editableRange(in: textView)
        defer { refreshSelectionFont() }
        if range.length == 0 {
            let font = (textView.typingAttributes[.font] as? NSFont)
                ?? NoteFonts.font(family: nil)
            textView.typingAttributes[.font] = transform(font)
        } else {
            guard textView.shouldChangeText(in: range, replacementString: nil) else { return }
            storage.enumerateAttribute(.font, in: range) { value, subrange, _ in
                storage.addAttribute(
                    .font,
                    value: transform((value as? NSFont) ?? NoteFonts.font(family: nil)),
                    range: subrange
                )
            }
            textView.didChangeText()
        }
    }

    private func toggleFontTrait(_ trait: NSFontTraitMask) {
        applyFont { font in
            let manager = NSFontManager.shared
            return manager.traits(of: font).contains(trait)
                ? manager.convert(font, toNotHaveTrait: trait)
                : manager.convert(font, toHaveTrait: trait)
        }
    }

    private func applyAttribute(_ key: NSAttributedString.Key, value: Any?) {
        guard let textView, let storage = textView.textStorage else { return }
        let range = editableRange(in: textView)
        if range.length == 0 {
            if let value { textView.typingAttributes[key] = value }
            else { textView.typingAttributes.removeValue(forKey: key) }
            return
        }
        guard textView.shouldChangeText(in: range, replacementString: nil) else { return }
        if let value { storage.addAttribute(key, value: value, range: range) }
        else { storage.removeAttribute(key, range: range) }
        textView.didChangeText()
    }

    private func editableRange(in textView: NSTextView) -> NSRange {
        let range = textView.selectedRange()
        return range.location == NSNotFound ? NSRange(location: 0, length: 0) : range
    }

    private func paragraphRange(in textView: NSTextView) -> NSRange {
        (textView.string as NSString).paragraphRange(for: editableRange(in: textView))
    }

    private func selectedStringAttribute(_ key: NSAttributedString.Key) -> String? {
        guard let textView, let storage = textView.textStorage, storage.length > 0 else { return nil }
        let location = min(textView.selectedRange().location, storage.length - 1)
        return storage.attribute(key, at: location, effectiveRange: nil) as? String
    }

    private func mutateSelectedTable(
        action: String,
        mutation: (inout NoteTableBlock, String?, String?) -> Void
    ) {
        guard let tableID = selectedStringAttribute(.noteTableID) else { return }
        let rowID = selectedStringAttribute(.noteRowID)
        let columnID = selectedStringAttribute(.noteColumnID)
        var updated = document
        guard let index = updated.blocks.firstIndex(where: { $0.id == tableID }),
              case .table(var table) = updated.blocks[index] else { return }
        mutation(&table, rowID, columnID)
        updated.blocks[index] = .table(table.normalized())
        replaceDocument(updated, selecting: selectedStringAttribute(.noteCellID), action: action)
    }

    fileprivate func replaceDocument(
        _ updated: NoteDocument,
        selecting cellID: String? = nil,
        action: String
    ) {
        guard let textView else { return }
        let previous = document
        textView.undoManager?.registerUndo(withTarget: self) { controller in
            controller.replaceDocument(previous, action: action)
        }
        textView.undoManager?.setActionName(action)
        document = updated.normalized()
        textView.textStorage?.setAttributedString(NoteAttributedDocument.render(document))
        documentText = NSAttributedString(attributedString: textView.attributedString())
        onChange?(document)
        textView.needsDisplay = true
        textView.checkText(in: NSRange(location: 0, length: textView.string.utf16.count),
                           types: NSTextCheckingResult.CheckingType.spelling.rawValue, options: [:])
        refreshUndoState()
        if let cellID, let range = textView.textStorage?.range(ofNoteAttribute: .noteCellID, value: cellID) {
            textView.setSelectedRange(NSRange(location: range.location, length: 0))
        }
    }
}

struct NoteEditor: NSViewRepresentable {
    @Environment(\.openURL) private var openURL
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.colorScheme) private var colorScheme
    @Binding var document: NoteDocument
    let controller: NoteEditorController
    var dictationEditor: DictationEditor? = nil
    var dictationIdentity = ""
    /// Layout only: grow to the text's height and pass scrolling to the parent.
    var sizesToContent = false
    /// Page flow editing: task metadata and checkboxes, one component per
    /// paragraph on Enter, and undo fenced at incoming changes. Only Page text
    /// flows set this; an embedded original Note keeps ordinary Notes editing.
    var editsPageFlow = false
    var onFocus: ((NoteEditorController) -> Void)?
    var sharedUndoManager: UndoManager?
    /// Items placed first in the text view's right-click menu.
    var contextMenuItems: (() -> [NSMenuItem])?

    func makeCoordinator() -> Coordinator { Coordinator(parent: self) }

    func makeNSView(context: Context) -> NSScrollView {
        let scrollView = NoteDocumentScrollView()
        scrollView.passesScrollingToParent = sizesToContent
        scrollView.appearance = NSAppearance(named: colorScheme == .dark ? .darkAqua : .aqua)
        scrollView.drawsBackground = false
        scrollView.hasVerticalScroller = false
        scrollView.hasHorizontalScroller = false
        scrollView.borderType = .noBorder

        let textView = NoteTextView(usingTextLayoutManager: true)
        textView.sharedUndoManager = sharedUndoManager
        textView.contextMenuItems = contextMenuItems
        textView.tableActions = isEnabled ? NoteTableActions(controller: controller) : nil
        textView.delegate = context.coordinator
        textView.drawsBackground = false
        textView.isRichText = true
        textView.isEditable = isEnabled
        textView.importsGraphics = false
        textView.allowsUndo = true
        textView.isContinuousSpellCheckingEnabled = true
        textView.isAutomaticSpellingCorrectionEnabled = false
        textView.isAutomaticLinkDetectionEnabled = true
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]
        textView.textContainerInset = NSSize(width: editsPageFlow ? 24 : 0, height: 8)
        textView.showsPageTasks = editsPageFlow
        textView.onToggleTask = { [weak coordinator = context.coordinator] id in coordinator?.toggleTask(id) }
        textView.textContainer?.widthTracksTextView = true
        textView.textContainer?.containerSize = NSSize(
            width: 0,
            height: CGFloat.greatestFiniteMagnitude
        )
        textView.typingAttributes = NoteAttributedDocument.defaultAttributes
        textView.textStorage?.setAttributedString(NoteAttributedDocument.render(document))
        scrollView.documentView = textView
        context.coordinator.bind(textView)
        controller.boundDictationEditor = dictationEditor
        textView.checkText(in: NSRange(location: 0, length: textView.string.utf16.count),
                           types: NSTextCheckingResult.CheckingType.spelling.rawValue, options: [:])
        dictationEditor?.bind(textView, identity: dictationIdentity)
        return scrollView
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: NSScrollView, context: Context) -> CGSize? {
        // Measure with TextKit 2. Reading `layoutManager` would permanently
        // switch the view to TextKit 1 and stop the highlight drawing.
        guard sizesToContent, let textView = nsView.documentView as? NSTextView,
              let container = textView.textContainer, let manager = textView.textLayoutManager else { return nil }
        let width = max(80, proposal.width ?? max(80, nsView.frame.width))
        textView.setFrameSize(NSSize(width: width, height: max(40, textView.frame.height)))
        container.containerSize = NSSize(width: max(20, width - textView.textContainerInset.width * 2),
                                         height: .greatestFiniteMagnitude)
        manager.ensureLayout(for: manager.documentRange)
        return CGSize(width: width, height: max(40, ceil(manager.usageBoundsForTextContainer.maxY + textView.textContainerInset.height * 2)))
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        context.coordinator.parent = self
        let appearanceName: NSAppearance.Name = colorScheme == .dark ? .darkAqua : .aqua
        if scrollView.appearance?.name != appearanceName {
            scrollView.appearance = NSAppearance(named: appearanceName)
            scrollView.documentView?.needsDisplay = true
        }
        guard let textView = scrollView.documentView as? NSTextView else { return }
        textView.isEditable = isEnabled
        (textView as? NoteTextView)?.contextMenuItems = contextMenuItems
        (textView as? NoteTextView)?.tableActions = isEnabled ? NoteTableActions(controller: controller) : nil
        dictationEditor?.bind(textView, identity: dictationIdentity)
        controller.bind(textView: textView, document: document) { updated in
            context.coordinator.emit(updated)
        }
        controller.boundDictationEditor = dictationEditor
        guard document != context.coordinator.lastDocument else { return }
        context.coordinator.apply(document, to: textView)
    }

    static func dismantleNSView(_ scrollView: NSScrollView, coordinator: Coordinator) {
        if let textView = scrollView.documentView as? NSTextView {
            coordinator.parent.controller.unbind(textView)
            textView.delegate = nil
        }
    }

    @MainActor
    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: NoteEditor
        var lastDocument: NoteDocument
        private var applying = false
        private var synchronizedText: NSAttributedString?
        // What the last parse found, and how much text at each end no edit
        // has touched since, so typing reparses only the paragraphs it changed.
        private var parseIndex: NoteParseIndex?
        private var unchangedPrefix = Int.max
        private var unchangedSuffix = Int.max
        private var editObserver: NSObjectProtocol?
        private weak var observedStorage: NSTextStorage?

        init(parent: NoteEditor) {
            self.parent = parent
            lastDocument = parent.document
        }

        isolated deinit {
            if let editObserver { NotificationCenter.default.removeObserver(editObserver) }
        }

        func textView(_ textView: NSTextView, clickedOnLink link: Any, at charIndex: Int) -> Bool {
            guard let url = (link as? URL) ?? (link as? String).flatMap(URL.init(string:)),
                  WebLinkDestination.accepts(url) else { return false }
            parent.openURL(url)
            return true
        }

        func bind(_ textView: NSTextView) {
            parent.controller.bind(textView: textView, document: parent.document) { [weak self] in
                self?.emit($0)
            }
            if let editObserver { NotificationCenter.default.removeObserver(editObserver) }
            observedStorage = textView.textStorage
            editObserver = NotificationCenter.default.addObserver(
                forName: NSTextStorage.didProcessEditingNotification, object: textView.textStorage, queue: nil
            ) { [weak self] _ in
                // Posted on the main thread, by the storage this view edits.
                MainActor.assumeIsolated { self?.noteEdit() }
            }
            restoreTypingAttributes(in: textView)
            synchronizedText = NSAttributedString(attributedString: textView.attributedString())
            indexRenderedText(in: textView)
        }

        func apply(_ document: NoteDocument, to textView: NSTextView) {
            if parent.editsPageFlow, document != lastDocument, Self.flowText(lastDocument) == Self.flowText(document) {
                // Only task fields changed. The text is unchanged, so keep
                // its undo history and refresh the stored task metadata in place.
                applying = true
                synchronizePageAttributes(document, in: textView)
                lastDocument = document
                parent.controller.adopt(document)
                synchronizedText = NSAttributedString(attributedString: textView.attributedString())
                applying = false
                return
            }
            applying = true
            let previous = lastDocument
            if parent.editsPageFlow {
                // A focused Page flow must never undo a snapshot over incoming
                // agent/component work. Native typing keeps its ordinary undo.
                textView.undoManager?.removeAllActions()
            } else {
                textView.undoManager?.registerUndo(withTarget: parent.controller) { controller in
                    controller.replaceDocument(previous, action: "Agent Edit")
                }
                textView.undoManager?.setActionName("Agent Edit")
            }
            let rendered = NoteAttributedDocument.render(document)
            let selection = NoteAttributedDocument.selectionAfterRefreshingValues(
                textView.selectedRange(), from: textView.attributedString(), to: rendered
            )
            textView.textStorage?.setAttributedString(rendered)
            textView.needsDisplay = true
            textView.setSelectedRange(selection)
            restoreTypingAttributes(in: textView)
            lastDocument = document
            indexRenderedText(in: textView)
            parent.controller.adopt(document)
            synchronizedText = NSAttributedString(attributedString: textView.attributedString())
            textView.checkText(in: NSRange(location: 0, length: textView.string.utf16.count),
                               types: NSTextCheckingResult.CheckingType.spelling.rawValue, options: [:])
            applying = false
        }

        /// What a Page flow shows: its blocks and each task's checkbox. Other
        /// fields belong to the task and never change the text.
        private static func flowText(_ document: NoteDocument) -> NoteDocument {
            var value = document
            let items = (document.boardItems ?? [:])
                .mapValues { BoardItem(task: $0.task.map { BoardTask(status: $0.status) }) }
                .filter { $0.value != BoardItem() }
            value.boardItems = items.isEmpty ? nil : items
            return value
        }

        func emit(_ proposed: NoteDocument) {
            var document = proposed
            if parent.editsPageFlow, let before = synchronizedText, let view = parent.controller.textView {
                let after = view.attributedString()
                let originals = Dictionary(lastDocument.blocks.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
                for index in document.blocks.indices {
                    let block = document.blocks[index]
                    guard let original = originals[block.id],
                          let oldRange = range(of: original, in: before), let newRange = range(of: block, in: after) else { continue }
                    let oldText = NSMutableAttributedString(attributedString: before.attributedSubstring(from: oldRange))
                    let newText = NSMutableAttributedString(attributedString: after.attributedSubstring(from: newRange))
                    oldText.removeAttribute(.notePageItem, range: NSRange(location: 0, length: oldText.length))
                    newText.removeAttribute(.notePageItem, range: NSRange(location: 0, length: newText.length))
                    // Parsing adds explicit native defaults. An untouched block
                    // must keep its exact original runs, or an unrelated agent
                    // edit can look like a conflicting local formatting change.
                    if oldText.isEqual(to: newText) { document.blocks[index] = original }
                }
                synchronizePageAttributes(document, in: view)
                synchronizedText = NSAttributedString(attributedString: view.attributedString())
            }
            lastDocument = document
            parent.controller.adopt(document)
            parent.document = document
        }

        private func range(of block: NoteBlock, in text: NSAttributedString) -> NSRange? {
            let key: NSAttributedString.Key
            if case .table = block { key = .noteTableID } else { key = .noteBlockID }
            var found: NSRange?
            text.enumerateAttribute(key, in: NSRange(location: 0, length: text.length)) { value, range, _ in
                guard value as? String == block.id else { return }
                if let previous = found { found = NSUnionRange(previous, range) } else { found = range }
            }
            return found
        }

        private func synchronizePageAttributes(_ document: NoteDocument, in view: NSTextView) {
            guard let storage = view.textStorage, storage.length > 0 else { return }
            let string = storage.string as NSString
            var offset = 0, index = 0
            var tables = Set<String>()
            storage.beginEditing()
            while offset < storage.length {
                let range = string.paragraphRange(for: NSRange(location: offset, length: 0))
                let attributes = storage.attributes(at: offset, effectiveRange: nil)
                let block: NoteBlock
                if let tableID = attributes[.noteTableID] as? String {
                    guard let table = document.blocks.first(where: { $0.id == tableID }) else { break }
                    block = table
                    if tables.insert(tableID).inserted { index += 1 }
                } else {
                    guard index < document.blocks.count else { break }
                    block = document.blocks[index]
                    index += 1
                    storage.addAttribute(.noteBlockID, value: block.id, range: range)
                }
                if let item = document.boardItems?[block.id], let encoded = try? JSONEncoder().encode(item) {
                    storage.addAttributes([.notePageItem: encoded, .notePageItemID: block.id], range: range)
                } else {
                    storage.removeAttribute(.notePageItem, range: range)
                    storage.removeAttribute(.notePageItemID, range: range)
                }
                if case .table(let table) = block, let encoded = try? JSONEncoder().encode(table) {
                    storage.addAttribute(.noteTableDefinition, value: encoded, range: range)
                }
                guard range.length > 0 else { break }
                offset = NSMaxRange(range)
            }
            storage.endEditing()
            restoreTypingAttributes(in: view)
        }

        private func noteEdit() {
            guard let storage = observedStorage, storage.editedMask.contains(.editedCharacters) || storage.editedMask.contains(.editedAttributes) else { return }
            let edited = storage.editedRange
            unchangedPrefix = min(unchangedPrefix, edited.location)
            unchangedSuffix = min(unchangedSuffix, storage.length - NSMaxRange(edited))
        }

        func textDidChange(_ notification: Notification) {
            guard !applying, let textView = notification.object as? NSTextView else { return }
            if !textView.hasMarkedText(), let storage = textView.textStorage,
               NoteAttributedDocument.normalizeParagraphs(storage, renewsDuplicateIDs: lastDocument.kind != .canvas) {
                restoreTypingAttributes(in: textView)
            }
            emit(parseChanges(in: textView))
        }

        /// The document the text now shows, reparsing only what changed.
        private func parseChanges(in textView: NSTextView) -> NoteDocument {
            defer { unchangedPrefix = .max; unchangedSuffix = .max }
            let text = textView.attributedString()
            if var index = parseIndex,
               let document = NoteAttributedDocument.reparse(text, basedOn: lastDocument, index: &index,
                                                             unchangedPrefix: unchangedPrefix, unchangedSuffix: unchangedSuffix) {
                parseIndex = index
                return document
            }
            var index: NoteParseIndex? = NoteParseIndex()
            index?.nativeLists = parseIndex?.nativeLists ?? [:]
            index?.retainedLists = parseIndex?.retainedLists ?? []
            let document = NoteAttributedDocument.parse(text, basedOn: lastDocument, index: &index)
            parseIndex = index
            return document
        }

        /// Learns the lists of freshly rendered text, keeping the document's
        /// saved list identities, before any edit needs them.
        private func indexRenderedText(in textView: NSTextView) {
            var index: NoteParseIndex? = NoteParseIndex()
            _ = NoteAttributedDocument.parse(textView.attributedString(), basedOn: lastDocument, index: &index)
            parseIndex = index
            unchangedPrefix = .max
            unchangedSuffix = .max
        }

        func toggleTask(_ id: String) {
            guard parent.editsPageFlow, let textView = parent.controller.textView, textView.isEditable,
                  let storage = textView.textStorage else { return }
            parent.controller.performEdit(action: "Toggle Task") {
                var changes: [(NSRange, Data)] = []
                storage.enumerateAttribute(.notePageItem, in: NSRange(location: 0, length: storage.length)) { value, range, _ in
                    let attributes = storage.attributes(at: range.location, effectiveRange: nil)
                    guard (attributes[.noteBlockID] as? String ?? attributes[.noteTableID] as? String) == id,
                          let data = value as? Data, var item = try? JSONDecoder().decode(BoardItem.self, from: data),
                          item.task != nil else { return }
                    let nextStatus: BoardTaskStatus = item.task?.status == .done ? .todo : .done
                    item.task?.status = nextStatus
                    if let encoded = try? JSONEncoder().encode(item) { changes.append((range, encoded)) }
                }
                for (range, data) in changes { storage.addAttribute(.notePageItem, value: data, range: range) }
                textView.didChangeText()
            }
        }

        func textView(_ textView: NSTextView, shouldChangeTextIn range: NSRange, replacementString: String?) -> Bool {
            guard !applying, textView.isEditable, !textView.hasMarkedText(), let replacementString else { return true }
            let string = textView.string as NSString
            let restoring = textView.undoManager?.isUndoing == true || textView.undoManager?.isRedoing == true
            // Direct text edits detach that value, while native formatting keeps
            // its metadata. Undo restores the text and link together.
            if !restoring, let storage = textView.textStorage {
                let touchedIDs = NoteAttributedDocument.valueIDs(touchedBy: range, in: storage)
                if !touchedIDs.isEmpty {
                    parent.controller.performEdit(action: "Edit Linked Value") {
                        applying = true
                        var linkedRanges: [NSRange] = []
                        storage.enumerateAttribute(.noteDatabaseValueID, in: NSRange(location: 0, length: storage.length)) { value, range, _ in
                            if let id = value as? String, touchedIDs.contains(id) { linkedRanges.append(range) }
                        }
                        for linkedRange in linkedRanges {
                            storage.removeAttribute(.noteDatabaseLink, range: linkedRange)
                            storage.removeAttribute(.noteDatabaseValueID, range: linkedRange)
                        }
                        textView.typingAttributes.removeValue(forKey: .noteDatabaseLink)
                        textView.typingAttributes.removeValue(forKey: .noteDatabaseValueID)
                        textView.insertText(replacementString, replacementRange: range)
                        applying = false
                        emit(NoteAttributedDocument.parse(textView.attributedString(), basedOn: lastDocument))
                    }
                    return false
                }
            }
            // Nothing joins a table cell, as in Word and Google Docs: deleting
            // the break beside a table only removes an empty paragraph there.
            if !restoring, replacementString.isEmpty, range.length == 1, let storage = textView.textStorage,
               string.character(at: range.location) == 10 {
                let before = storage.attribute(.noteCellID, at: range.location, effectiveRange: nil)
                let after = NSMaxRange(range) < storage.length
                    ? storage.attribute(.noteCellID, at: NSMaxRange(range), effectiveRange: nil) : nil
                if before != nil || after != nil {
                    let paragraph = string.paragraphRange(for: range)
                    if before == nil, paragraph.location == range.location { return true }
                    if after == nil, before != nil, NSMaxRange(range) < storage.length,
                       string.character(at: NSMaxRange(range)) == 10 {
                        let empty = NSRange(location: NSMaxRange(range), length: 1)
                        parent.controller.performEdit(action: "Delete") {
                            applying = true
                            guard textView.shouldChangeText(in: empty, replacementString: "") else { applying = false; return }
                            storage.replaceCharacters(in: empty, with: "")
                            textView.setSelectedRange(NSRange(location: range.location, length: 0))
                            restoreTypingAttributes(in: textView)
                            applying = false
                            textView.didChangeText()
                        }
                    }
                    return false
                }
            }
            // Deleting across a paragraph break joins paragraphs into one block.
            // Pastes and drops over such a selection stay native (they carry
            // formatting); normalizing afterwards makes them whole blocks.
            if !restoring, replacementString.isEmpty, range.length > 0, let storage = textView.textStorage,
               string.rangeOfCharacter(from: .newlines, options: [], range: range).location != NSNotFound,
               !touchesTable(range, in: storage) {
                join(deleting: range, in: textView, storage: storage)
                return false
            }
            // "- ", "* " and "1. " at the start of body text begin a list. The
            // space goes in as typed and the list follows, so one Undo returns
            // exactly what was typed and a second removes the space.
            guard !restoring, replacementString == " ", range.length == 0 else { return true }
            let paragraph = string.paragraphRange(for: range)
            let prefix = string.substring(with: NSRange(location: paragraph.location, length: range.location - paragraph.location))
            let list: NoteParagraphStyle? = switch prefix {
            case "-", "*": .bulletedList
            case "1.": .numberedList
            default: nil
            }
            guard let list, paragraph.location < string.length,
                  let attributes = textView.textStorage?.attributes(at: paragraph.location, effectiveRange: nil),
                  attributes[.noteTableID] == nil,
                  (attributes[.noteBlockStyle] as? String ?? NoteParagraphStyle.paragraph.rawValue) == NoteParagraphStyle.paragraph.rawValue
            else { return true }
            DispatchQueue.main.async { [weak self, weak textView] in
                guard let self, let textView else { return }
                self.beginList(list, replacing: prefix + " ", at: paragraph.location, in: textView)
            }
            return true
        }

        private func beginList(_ list: NoteParagraphStyle, replacing marker: String, at location: Int, in textView: NSTextView) {
            let string = textView.string as NSString
            let markerLength = (marker as NSString).length
            guard !applying, textView.isEditable, !textView.hasMarkedText(), location + markerLength <= string.length,
                  string.paragraphRange(for: NSRange(location: location, length: 0)).location == location,
                  string.substring(with: NSRange(location: location, length: markerLength)) == marker,
                  (textView.textStorage?.attribute(.noteBlockStyle, at: location, effectiveRange: nil) as? String
                    ?? NoteParagraphStyle.paragraph.rawValue) == NoteParagraphStyle.paragraph.rawValue else { return }
            parent.controller.performEdit(action: list == .numberedList ? "Numbered List" : "Bulleted List") {
                applying = true
                // The selection may have moved since the space was typed.
                let selection = textView.selectedRange()
                func shifted(_ position: Int) -> Int {
                    position <= location ? position : max(location, position - markerLength)
                }
                textView.insertText("", replacementRange: NSRange(location: location, length: markerLength))
                textView.setSelectedRange(NSRange(location: location, length: 0))
                parent.controller.setParagraphStyle(list)
                let start = shifted(selection.location)
                textView.setSelectedRange(NSRange(location: start, length: max(0, shifted(NSMaxRange(selection)) - start)))
                applying = false
                emit(NoteAttributedDocument.parse(textView.attributedString(), basedOn: lastDocument))
            }
        }

        private func touchesTable(_ range: NSRange, in storage: NSTextStorage) -> Bool {
            let string = storage.string as NSString
            // The paragraphs the range touches, and the one its last break joins.
            let around = string.paragraphRange(for: NSRange(location: range.location,
                                                            length: min(range.length + 1, storage.length - range.location)))
            var found = false
            storage.enumerateAttribute(.noteTableID, in: around) { value, _, stop in
                if value != nil { found = true; stop.pointee = true }
            }
            return found
        }

        /// Deletes a range that crosses paragraph breaks. The joined paragraph
        /// is the first one, as in Google Docs and Pages, unless that first
        /// paragraph was blank: deleting a blank line keeps what follows it.
        /// Removing whole paragraphs leaves the next one as it was, and
        /// deleting everything leaves one empty body paragraph.
        private func join(deleting range: NSRange, in textView: NSTextView, storage: NSTextStorage) {
            let string = storage.string as NSString
            let first = string.paragraphRange(for: NSRange(location: range.location, length: 0))
            let endsAtParagraph = NSMaxRange(range) == storage.length
                || string.paragraphRange(for: NSRange(location: NSMaxRange(range), length: 0)).location == NSMaxRange(range)
            let firstIsBlank = string.substring(with: first).trimmingCharacters(in: .newlines).isEmpty
            let everything = range.location == 0 && NSMaxRange(range) == storage.length
            let blockKeys: [NSAttributedString.Key] = [.noteBlockID, .noteBlockStyle, .paragraphStyle, .notePageItem, .notePageItemID]
            // The style of the paragraph whose remaining text moves up.
            let movedStyle = NSMaxRange(range) < storage.length
                ? (storage.attribute(.noteBlockStyle, at: NSMaxRange(range), effectiveRange: nil) as? String)
                    .flatMap(NoteParagraphStyle.init(rawValue:)) ?? .paragraph
                : .paragraph
            var kept: [NSAttributedString.Key: Any]?
            if everything {
                kept = nil
            } else if range.location == first.location && endsAtParagraph {
                kept = nil
            } else if firstIsBlank, NSMaxRange(range) < storage.length {
                kept = storage.attributes(at: NSMaxRange(range), effectiveRange: nil).filter { blockKeys.contains($0.key) }
            } else {
                kept = storage.attributes(at: first.location, effectiveRange: nil).filter { blockKeys.contains($0.key) }
            }
            parent.controller.performEdit(action: "Delete") {
                applying = true
                guard textView.shouldChangeText(in: range, replacementString: "") else { applying = false; return }
                storage.beginEditing()
                storage.replaceCharacters(in: range, with: "")
                if let kept, storage.length > 0 {
                    let joined = (storage.string as NSString).paragraphRange(for: NSRange(location: min(range.location, storage.length - 1), length: 0))
                    for key in blockKeys {
                        if let value = kept[key] { storage.addAttribute(key, value: value, range: joined) }
                        else { storage.removeAttribute(key, range: joined) }
                    }
                    // Heading size and weight come from the paragraph's style:
                    // text joining a heading takes them, and heading text
                    // joining body text returns to the body's size and weight.
                    let keptStyle = (kept[.noteBlockStyle] as? String).flatMap(NoteParagraphStyle.init(rawValue:)) ?? .paragraph
                    let moved = NSRange(location: range.location, length: max(0, NSMaxRange(joined) - range.location))
                    if let headingSize = keptStyle.headingSize {
                        storage.enumerateAttribute(.font, in: joined) { value, subrange, _ in
                            let font = NSFontManager.shared.convert((value as? NSFont) ?? NoteFonts.font(family: nil), toSize: headingSize)
                            storage.addAttribute(.font, value: NSFontManager.shared.convert(font, toHaveTrait: .boldFontMask), range: subrange)
                        }
                    } else if movedStyle.headingSize != nil, moved.length > 0 {
                        storage.enumerateAttribute(.font, in: moved) { value, subrange, _ in
                            storage.addAttribute(.font, value: bodyFont(from: value as? NSFont), range: subrange)
                        }
                    }
                }
                storage.endEditing()
                textView.setSelectedRange(NSRange(location: range.location, length: 0))
                if everything {
                    var typing = NoteAttributedDocument.defaultAttributes
                    typing[.noteBlockID] = UUID().uuidString.lowercased()
                    typing[.noteBlockStyle] = NoteParagraphStyle.paragraph.rawValue
                    typing[.paragraphStyle] = paragraphStyle(for: .paragraph)
                    // One empty body paragraph, ended like every paragraph.
                    storage.replaceCharacters(in: NSRange(location: 0, length: 0), with: NSAttributedString(string: "\n", attributes: typing))
                    textView.setSelectedRange(NSRange(location: 0, length: 0))
                    textView.typingAttributes = typing
                } else {
                    restoreTypingAttributes(in: textView)
                }
                applying = false
                textView.didChangeText()
            }
        }

        func textView(_ textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
            guard !applying, textView.isEditable, !textView.hasMarkedText(), let storage = textView.textStorage else { return false }
            let selection = textView.selectedRange()
            let string = textView.string as NSString
            let range = string.paragraphRange(for: selection)
            let attributes = range.length > 0
                ? storage.attributes(at: range.location, effectiveRange: nil)
                : textView.typingAttributes
            let inTable = attributes[.noteTableID] != nil
            let style = (attributes[.noteBlockStyle] as? String).flatMap(NoteParagraphStyle.init(rawValue:)) ?? .paragraph
            let newline = commandSelector == #selector(NSTextView.insertNewline(_:))
            let backspace = commandSelector == #selector(NSTextView.deleteBackward(_:))
            // Tab and Shift-Tab nest list items from anywhere in them, for a
            // caret or a selection, as in Apple Notes and Pages.
            var selectsList = style.isList
            if !selectsList, selection.length > 0, range.length > 0 {
                storage.enumerateAttribute(.noteBlockStyle, in: range) { value, _, stop in
                    if (value as? String).flatMap(NoteParagraphStyle.init(rawValue:))?.isList == true { selectsList = true; stop.pointee = true }
                }
            }
            if !inTable, selectsList, range.length > 0,
               commandSelector == #selector(NSResponder.insertTab(_:)) || commandSelector == #selector(NSResponder.insertBacktab(_:)) {
                parent.controller.changeListDepth(by: commandSelector == #selector(NSResponder.insertTab(_:)) ? 1 : -1)
                return true
            }
            guard selection.length == 0 else { return false }
            let isEmpty = string.substring(with: range).trimmingCharacters(in: .newlines).isEmpty
            let contentLength = range.length - trailingBreakLength(range, in: string)
            let atStart = selection.location == range.location
            let atEnd = selection.location == range.location + contentLength
            if parent.editsPageFlow, isEmpty, newline || backspace,
               let data = attributes[.notePageItem] as? Data,
               var item = try? JSONDecoder().decode(BoardItem.self, from: data), item.task != nil {
                parent.controller.performEdit(action: "End Task List") {
                    item.task = nil
                    if let updated = try? JSONEncoder().encode(item) {
                        textView.textStorage?.addAttribute(.notePageItem, value: updated, range: range)
                        textView.typingAttributes[.notePageItem] = updated
                        textView.didChangeText()
                    }
                }
                return true
            }
            if !inTable, style.isList {
                let depth = ((attributes[.paragraphStyle] as? NSParagraphStyle)?.textLists.count ?? 1) - 1
                // Backspace at the start of an item, or Return on an empty one,
                // ends one level of the list: a nested item moves out a level,
                // a top-level item becomes body text and keeps its words.
                if (backspace && atStart && range.length > 0) || (newline && isEmpty) {
                    if depth > 0, range.length > 0 { parent.controller.changeListDepth(by: -1) }
                    else { parent.controller.setParagraphStyle(.paragraph) }
                    return true
                }
            }
            if parent.editsPageFlow, !inTable {
                if newline {
                    // Return at the end of a heading starts body text.
                    let pageStyle = style.headingSize != nil && atEnd ? .paragraph : style
                    parent.controller.performEdit(action: "New Paragraph") {
                        applying = true
                        let newID = UUID().uuidString.lowercased()
                        if selection.location == range.location, pageStyle == style {
                            var inserted = textView.typingAttributes
                            inserted[.noteBlockID] = newID
                            if let data = attributes[.notePageItem] as? Data,
                               let item = try? JSONDecoder().decode(BoardItem.self, from: data), item.task != nil,
                               let fresh = try? JSONEncoder().encode(BoardItem(task: BoardTask())) {
                                inserted[.notePageItem] = fresh; inserted[.notePageItemID] = newID
                            } else {
                                inserted.removeValue(forKey: .notePageItem); inserted.removeValue(forKey: .notePageItemID)
                            }
                            textView.insertText(NSAttributedString(string: "\n", attributes: inserted), replacementRange: selection)
                        } else if pageStyle.isList, let storage = textView.textStorage {
                            // The new item keeps this one's list and depth.
                            textView.insertText("\n", replacementRange: selection)
                            let next = (storage.string as NSString).paragraphRange(for: NSRange(location: min(selection.location + 1, storage.length), length: 0))
                            if next.length > 0, next.location == selection.location + 1 {
                                storage.addAttribute(.noteBlockID, value: newID, range: next)
                            }
                            textView.typingAttributes[.noteBlockID] = newID
                        } else {
                            textView.insertText("\n", replacementRange: selection)
                            parent.controller.setParagraphStyle(pageStyle, blockID: newID)
                        }
                        applying = false
                        emit(NoteAttributedDocument.parse(textView.attributedString(), basedOn: lastDocument))
                    }
                    return true
                }
                return false
            }
            guard !inTable, newline else { return false }
            if style.isList, range.length > 0 {
                splitListItem(at: selection.location, paragraph: range, atStart: atStart && !isEmpty, in: textView, storage: storage)
                return true
            }
            if style.headingSize != nil, atEnd, range.length > 0 {
                startBodyParagraph(after: selection.location, paragraph: range, in: textView, storage: storage)
                return true
            }
            return false
        }

        /// Return in a list item: the new item copies this one's list, depth
        /// and formatting, with its own identity. At an item's start the new
        /// empty item goes above and the text keeps its identity.
        private func splitListItem(at location: Int, paragraph: NSRange, atStart: Bool, in textView: NSTextView, storage: NSTextStorage) {
            parent.controller.performEdit(action: "New List Item") {
                applying = true
                let paragraphAttributes = storage.attributes(at: paragraph.location, effectiveRange: nil)
                var inserted = textView.typingAttributes
                for key in [NSAttributedString.Key.paragraphStyle, .noteBlockStyle, .noteBlockID] {
                    inserted[key] = paragraphAttributes[key]
                }
                inserted.removeValue(forKey: .link)
                let newID = UUID().uuidString.lowercased()
                if atStart { inserted[.noteBlockID] = newID }
                // A last paragraph without its own break gets one, so the new
                // item is a paragraph rather than the empty line after the text.
                let terminated = trailingBreakLength(paragraph, in: storage.string as NSString) > 0
                let breaks = NSMutableAttributedString(string: "\n", attributes: inserted)
                if !terminated && !atStart && location == NSMaxRange(paragraph) {
                    var next = inserted
                    next[.noteBlockID] = newID
                    breaks.append(NSAttributedString(string: "\n", attributes: next))
                }
                let at = NSRange(location: location, length: 0)
                guard textView.shouldChangeText(in: at, replacementString: breaks.string) else { applying = false; return }
                storage.replaceCharacters(in: at, with: breaks)
                textView.setSelectedRange(NSRange(location: location + 1, length: 0))
                var typing = inserted
                if !atStart {
                    let next = (storage.string as NSString).paragraphRange(for: NSRange(location: min(location + 1, storage.length), length: 0))
                    if next.length > 0, next.location == location + 1 { storage.addAttribute(.noteBlockID, value: newID, range: next) }
                    typing[.noteBlockID] = newID
                    // Split mid-item, typing takes the moved text's formatting;
                    // at the item's end it keeps the formatting being typed.
                    if next.length > 0, trailingBreakLength(next, in: storage.string as NSString) < next.length {
                        typing.merge(storage.attributes(at: location + 1, effectiveRange: nil)) { _, new in new }
                    }
                } else {
                    typing = storage.attributes(at: location + 1, effectiveRange: nil)
                }
                typing.removeValue(forKey: .noteDatabaseLink)
                typing.removeValue(forKey: .noteDatabaseValueID)
                textView.typingAttributes = typing
                applying = false
                textView.didChangeText()
            }
        }

        /// Return at the end of a heading: the next paragraph is body text, as
        /// in Word's "style for following paragraph".
        private func startBodyParagraph(after location: Int, paragraph: NSRange, in textView: NSTextView, storage: NSTextStorage) {
            parent.controller.performEdit(action: "New Paragraph") {
                applying = true
                var body = NoteAttributedDocument.defaultAttributes
                body[.noteBlockID] = UUID().uuidString.lowercased()
                body[.noteBlockStyle] = NoteParagraphStyle.paragraph.rawValue
                body[.paragraphStyle] = paragraphStyle(for: .paragraph)
                let heading = storage.attributes(at: paragraph.location, effectiveRange: nil)
                let at = NSRange(location: location, length: 0)
                guard textView.shouldChangeText(in: at, replacementString: "\n") else { applying = false; return }
                // The inserted break ends the heading; the heading's old break
                // now ends the new body paragraph.
                let terminated = trailingBreakLength(paragraph, in: storage.string as NSString) > 0
                let breaks = NSMutableAttributedString(string: "\n", attributes: heading)
                if !terminated { breaks.append(NSAttributedString(string: "\n", attributes: body)) }
                storage.replaceCharacters(in: at, with: breaks)
                let next = NSRange(location: location + 1, length: NSMaxRange(paragraph) + 1 - (location + 1) + (terminated ? 0 : 1))
                if next.length > 0, NSMaxRange(next) <= storage.length { storage.setAttributes(body, range: next) }
                textView.setSelectedRange(NSRange(location: location + 1, length: 0))
                textView.typingAttributes = body
                applying = false
                textView.didChangeText()
            }
        }

        func textViewDidChangeSelection(_ notification: Notification) {
            guard !applying, let textView = notification.object as? NSTextView else { return }
            restoreTypingAttributes(in: textView)
            parent.controller.refreshSelectionFont()
            if textView.window?.firstResponder === textView { parent.onFocus?(parent.controller) }
        }

        private func restoreTypingAttributes(in textView: NSTextView) {
            guard let storage = textView.textStorage, storage.length > 0 else { return }
            let selection = textView.selectedRange()
            guard selection.length == 0, selection.location <= storage.length else { return }
            // The empty line after the final break (where ⌘↓ goes) belongs to
            // no paragraph and shows no marker; typing there starts body text.
            if selection.location == storage.length, !parent.editsPageFlow,
               (storage.string as NSString).character(at: storage.length - 1) == 10,
               storage.attribute(.noteTableID, at: storage.length - 1, effectiveRange: nil) == nil {
                var attributes = NoteAttributedDocument.defaultAttributes
                attributes[.noteBlockID] = UUID().uuidString.lowercased()
                attributes[.noteBlockStyle] = NoteParagraphStyle.paragraph.rawValue
                attributes[.paragraphStyle] = paragraphStyle(for: .paragraph)
                textView.typingAttributes = attributes
                return
            }
            let paragraph = (textView.string as NSString).paragraphRange(for: selection)
            let location = min(storage.length - 1, selection.location > paragraph.location ? selection.location - 1 : selection.location)
            var attributes = storage.attributes(at: location, effectiveRange: nil)
            attributes.removeValue(forKey: .noteDatabaseLink)
            attributes.removeValue(forKey: .noteDatabaseValueID)
            textView.typingAttributes = attributes
        }

        func textDidBeginEditing(_ notification: Notification) {
            parent.onFocus?(parent.controller)
            if let editor = parent.dictationEditor { DictationModel.shared.activeEditor = editor }
        }
    }
}

private final class NoteDocumentScrollView: NSScrollView {
    var passesScrollingToParent = false
    override func scrollWheel(with event: NSEvent) {
        if passesScrollingToParent { nextResponder?.scrollWheel(with: event) }
        else { super.scrollWheel(with: event) }
    }
}

/// Table changes a note's text view offers in its menu and at a table's edges.
struct NoteTableActions {
    var addRow: () -> Void
    var addColumn: () -> Void
    var removeRow: () -> Void
    var removeColumn: () -> Void
    var deleteTable: () -> Void

    @MainActor init(controller: NoteEditorController) {
        addRow = { [weak controller] in controller?.addTableRow() }
        addColumn = { [weak controller] in controller?.addTableColumn() }
        removeRow = { [weak controller] in controller?.removeTableRow() }
        removeColumn = { [weak controller] in controller?.removeTableColumn() }
        deleteTable = { [weak controller] in controller?.deleteTable() }
    }
}

private final class NoteTextView: NSTextView {
    var sharedUndoManager: UndoManager?
    var showsPageTasks = false
    var onToggleTask: ((String) -> Void)?
    var contextMenuItems: (() -> [NSMenuItem])?
    private var taskRegions: [(String, NSRect)] = []
    private var taskElements: [PageTaskAccessibilityElement] = []
    // Each note owns its editing history; the window's title fields and other
    // editors must not become targets of these toolbar actions.
    private let noteUndoManager = UndoManager()
    private var standardLinkTextAttributes: [NSAttributedString.Key: Any]?
    private var didCaptureStandardLinkTextAttributes = false
    override var undoManager: UndoManager? { sharedUndoManager ?? noteUndoManager }

    override func insertText(_ insertString: Any, replacementRange: NSRange) {
        guard let attributed = insertString as? NSAttributedString else {
            super.insertText(insertString, replacementRange: replacementRange)
            return
        }
        // Pasted live values are independent locations, even in the same note.
        let copy = NSMutableAttributedString(attributedString: attributed)
        var identities: [String: String] = [:]
        attributed.enumerateAttribute(.noteDatabaseValueID, in: NSRange(location: 0, length: attributed.length)) { value, range, _ in
            guard let original = value as? String else { return }
            let identity = identities[original] ?? UUID().uuidString.lowercased()
            identities[original] = identity
            copy.addAttribute(.noteDatabaseValueID, value: identity, range: range)
        }
        super.insertText(copy, replacementRange: replacementRange)
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        let menu = super.menu(for: event)
        guard isEditable, contextMenuItems != nil || tableActions != nil else { return menu }
        // Additions land at the clicked place unless it is inside the selection.
        let index = characterIndexForInsertion(at: convert(event.locationInWindow, from: nil))
        if window?.firstResponder !== self { window?.makeFirstResponder(self) }
        if !NSLocationInRange(index, selectedRange()) || selectedRange().length == 0 {
            setSelectedRange(NSRange(location: index, length: 0))
        }
        var items = contextMenuItems?() ?? []
        if let tableActions, let storage = textStorage, storage.length > 0,
           storage.attribute(.noteTableID, at: min(selectedRange().location, storage.length - 1), effectiveRange: nil) != nil {
            items = [ClosureMenuItem("Insert Row Below", handler: tableActions.addRow),
                     ClosureMenuItem("Insert Column Right", handler: tableActions.addColumn),
                     ClosureMenuItem("Delete Row", handler: tableActions.removeRow),
                     ClosureMenuItem("Delete Column", handler: tableActions.removeColumn),
                     ClosureMenuItem("Delete Table", handler: tableActions.deleteTable),
                     .separator()] + items
        }
        guard !items.isEmpty else { return menu }
        let result = menu ?? NSMenu()
        result.insertItem(.separator(), at: 0)
        for item in items.reversed() { result.insertItem(item, at: 0) }
        return result
    }

    // MARK: Growing a table from its edges

    /// The editor's table changes, which act on the table holding the selection.
    var tableActions: NoteTableActions?
    private lazy var addColumnButton = tableEdgeButton("Add column", action: #selector(addColumnAtEdge))
    private lazy var addRowButton = tableEdgeButton("Add row", action: #selector(addRowAtEdge))
    private var hoveredTableEnd: Int?

    private func tableEdgeButton(_ label: String, action: Selector) -> NSButton {
        let button = NSButton(image: NSImage(systemSymbolName: "plus.circle.fill", accessibilityDescription: label) ?? NSImage(),
                              target: self, action: action)
        button.isBordered = false
        button.contentTintColor = .secondaryLabelColor
        button.toolTip = label
        button.setAccessibilityLabel(label)
        button.frame = NSRect(x: 0, y: 0, width: 18, height: 18)
        button.isHidden = true
        addSubview(button)
        return button
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        guard !trackingAreas.contains(where: { $0.userInfo?["noteTables"] != nil }) else { return }
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
                                       owner: self, userInfo: ["noteTables": true]))
    }

    override func mouseMoved(with event: NSEvent) {
        super.mouseMoved(with: event)
        showTableEdges(near: convert(event.locationInWindow, from: nil))
    }

    override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        showTableEdges(near: nil)
    }

    /// Shows the edge buttons of the table under the pointer: one beside its
    /// right edge for a column, one under its bottom edge for a row.
    private func showTableEdges(near point: NSPoint?) {
        guard isEditable, tableActions != nil, let point, let storage = textStorage, let window, storage.length > 0 else {
            addColumnButton.isHidden = true; addRowButton.isHidden = true; hoveredTableEnd = nil
            return
        }
        var tables: [NSRange] = []
        storage.enumerateAttribute(.noteTableID, in: NSRange(location: 0, length: storage.length)) { value, range, _ in
            if value != nil, range.length > 0 { tables.append(range) }
        }
        func line(_ location: Int) -> NSRect {
            convert(window.convertFromScreen(firstRect(forCharacterRange: NSRange(location: location, length: 0), actualRange: nil)), from: nil)
        }
        let left = textContainerOrigin.x
        let right = left + (textContainer?.size.width ?? bounds.width)
        var found: (rect: NSRect, end: Int)?
        for range in tables {
            let first = line(range.location), last = line(NSMaxRange(range) - 1)
            let rect = NSRect(x: left, y: min(first.minY, last.minY) - 8, width: right - left,
                              height: max(first.maxY, last.maxY) - min(first.minY, last.minY) + 16)
            if rect.insetBy(dx: -28, dy: -24).contains(point) { found = (rect, NSMaxRange(range) - 1); break }
        }
        guard let found else {
            addColumnButton.isHidden = true; addRowButton.isHidden = true; hoveredTableEnd = nil
            return
        }
        hoveredTableEnd = found.end
        addColumnButton.setFrameOrigin(NSPoint(x: min(found.rect.maxX + 3, bounds.width - 19), y: found.rect.midY - 9))
        addRowButton.setFrameOrigin(NSPoint(x: found.rect.minX, y: found.rect.maxY - 9))
        addColumnButton.isHidden = false; addRowButton.isHidden = false
    }

    /// Edge buttons add after the last row or column.
    private func selectTableEnd() -> Bool {
        guard let end = hoveredTableEnd, let storage = textStorage, end < storage.length else { return false }
        window?.makeFirstResponder(self)
        setSelectedRange(NSRange(location: end, length: 0))
        return true
    }

    @objc private func addColumnAtEdge() { if selectTableEnd() { tableActions?.addColumn() } }
    @objc private func addRowAtEdge() { if selectTableEnd() { tableActions?.addRow() } }

    @objc func undo(_ sender: Any?) {
        guard isEditable, let manager = undoManager, manager.canUndo else { return }
        breakUndoCoalescing()
        manager.undo()
    }

    @objc func redo(_ sender: Any?) {
        guard isEditable, let manager = undoManager, manager.canRedo else { return }
        breakUndoCoalescing()
        manager.redo()
    }

    override func validateUserInterfaceItem(_ item: NSValidatedUserInterfaceItem) -> Bool {
        switch item.action {
        case #selector(undo(_:)): return isEditable && undoManager?.canUndo == true
        case #selector(redo(_:)): return isEditable && undoManager?.canRedo == true
        default: return super.validateUserInterfaceItem(item)
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        insertionPointColor = WovenColors.noteForeground()
        if !didCaptureStandardLinkTextAttributes {
            standardLinkTextAttributes = linkTextAttributes
            didCaptureStandardLinkTextAttributes = true
        }
        if WovenColors.isDark(effectiveAppearance) {
            var attributes = standardLinkTextAttributes ?? [:]
            attributes[.foregroundColor] = WovenColors.success
            linkTextAttributes = attributes
        } else {
            linkTextAttributes = standardLinkTextAttributes
        }
        needsDisplay = true
    }

    override func didChangeText() {
        super.didChangeText()
        needsDisplay = true
    }

    override func drawBackground(in rect: NSRect) {
        drawHighlights(in: rect)
        super.drawBackground(in: rect)
        drawPageTasks()
    }

    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        if let (id, _) = taskRegions.first(where: { $0.1.insetBy(dx: -4, dy: -4).contains(point) }), isEditable {
            toggleTask(id)
            return
        }
        super.mouseDown(with: event)
    }

    @discardableResult fileprivate func toggleTask(_ id: String) -> Bool {
        guard isEditable, let onToggleTask else { return false }
        window?.makeFirstResponder(self)
        if let storage = textStorage {
            storage.enumerateAttributes(in: NSRange(location: 0, length: storage.length)) { values, range, stop in
                guard (values[.noteBlockID] as? String ?? values[.noteTableID] as? String) == id else { return }
                setSelectedRange(NSRange(location: range.location, length: 0))
                stop.pointee = true
            }
        }
        onToggleTask(id)
        return true
    }

    /// The checkboxes are drawn, so expose each one to VoiceOver as a checkbox
    /// that names its task and can be pressed.
    override func accessibilityChildren() -> [Any]? {
        let children = super.accessibilityChildren() ?? []
        return taskElements.isEmpty ? children : children + taskElements
    }

    private func drawPageTasks() {
        taskRegions.removeAll()
        var tasks: [(id: String, label: String, done: Bool, frame: NSRect)] = []
        defer { updateTaskElements(tasks) }
        guard showsPageTasks, let storage = textStorage, let window else { return }
        var drawn = Set<String>()
        storage.enumerateAttribute(.notePageItem, in: NSRange(location: 0, length: storage.length)) { value, range, _ in
            let attributes = storage.attributes(at: range.location, effectiveRange: nil)
            guard let id = attributes[.noteBlockID] as? String ?? attributes[.noteTableID] as? String,
                  drawn.insert(id).inserted, let data = value as? Data,
                  let item = try? JSONDecoder().decode(BoardItem.self, from: data), let task = item.task else { return }
            let screen = firstRect(forCharacterRange: NSRange(location: range.location, length: 0), actualRange: nil)
            let line = convert(window.convertFromScreen(screen), from: nil)
            let frame = NSRect(x: 3, y: line.midY - 6, width: 12, height: 12)
            taskRegions.append((id, frame))
            let paragraph = (storage.string as NSString).paragraphRange(for: NSRange(location: range.location, length: 0))
            let text = (storage.string as NSString).substring(with: paragraph)
                .replacingOccurrences(of: "\u{2028}", with: " ").trimmingCharacters(in: .whitespacesAndNewlines)
            tasks.append((id, text.isEmpty ? "Task" : String(text.prefix(120)), task.status == .done, frame))
            let outline = NSBezierPath(roundedRect: frame, xRadius: 3, yRadius: 3)
            WovenColors.noteForeground().withAlphaComponent(0.6).setStroke()
            outline.lineWidth = 1
            outline.stroke()
            if task.status == .done {
                WovenColors.success.setStroke()
                let check = NSBezierPath()
                check.move(to: NSPoint(x: frame.minX + 2, y: frame.midY))
                check.line(to: NSPoint(x: frame.minX + 5, y: frame.maxY - 3))
                check.line(to: NSPoint(x: frame.maxX - 2, y: frame.minY + 3))
                check.lineWidth = 1.5
                check.stroke()
            }
        }
    }

    private func updateTaskElements(_ tasks: [(id: String, label: String, done: Bool, frame: NSRect)]) {
        let changed = tasks.count != taskElements.count
            || zip(tasks, taskElements).contains { task, element in
                task.id != element.taskID || task.label != element.accessibilityLabel()
                    || task.done != element.isChecked
            }
        if changed {
            taskElements = tasks.map { task in
                let element = PageTaskAccessibilityElement(taskID: task.id, owner: self)
                element.setAccessibilityLabel(task.label)
                element.isChecked = task.done
                return element
            }
        }
        for (task, element) in zip(tasks, taskElements) {
            element.setAccessibilityFrameInParentSpace(task.frame.insetBy(dx: -4, dy: -4))
            element.setAccessibilityEnabled(isEditable)
        }
        if changed { NSAccessibility.post(element: self, notification: .layoutChanged) }
    }

    private func drawHighlights(in rect: NSRect) {
        guard let manager = textLayoutManager,
              let content = manager.textContentManager,
              let storage = textStorage else { return }
        let viewport = manager.textViewportLayoutController.viewportRange ?? content.documentRange
        manager.ensureLayout(for: viewport)
        let start = content.documentRange.location
        let visibleRange = NSRange(
            location: content.offset(from: start, to: viewport.location),
            length: content.offset(from: viewport.location, to: viewport.endLocation)
        )
        guard visibleRange.location >= 0, NSMaxRange(visibleRange) <= storage.length else { return }
        let origin = textContainerOrigin
        storage.enumerateAttribute(.backgroundColor, in: visibleRange) { value, range, _ in
            guard let color = value as? NSColor,
                  let lower = content.location(start, offsetBy: range.location),
                  let upper = content.location(lower, offsetBy: range.length),
                  let textRange = NSTextRange(location: lower, end: upper) else { return }
            // Native list markers inherit the first character's background and
            // paint it over the selection. Draw highlights behind native selection
            // instead, keeping the document attributes for saving and copying.
            manager.addRenderingAttribute(.backgroundColor, value: NSNull(), for: textRange)
            color.setFill()
            manager.enumerateTextSegments(in: textRange, type: .standard, options: []) { _, frame, _, _ in
                let background = frame.offsetBy(dx: origin.x, dy: origin.y)
                if background.intersects(rect) { background.fill() }
                return true
            }
        }
    }
}

/// A drawn Page task checkbox, as VoiceOver sees it.
private final class PageTaskAccessibilityElement: NSAccessibilityElement {
    let taskID: String
    weak var owner: NoteTextView?
    var isChecked = false {
        didSet { setAccessibilityValue(NSNumber(value: isChecked ? 1 : 0)) }
    }

    init(taskID: String, owner: NoteTextView) {
        self.taskID = taskID
        self.owner = owner
        super.init()
        setAccessibilityRole(.checkBox)
        setAccessibilityParent(owner)
        setAccessibilityValue(NSNumber(value: 0))
        setAccessibilityHelp("Completes or reopens this task.")
    }

    override func accessibilityPerformPress() -> Bool {
        // Accessibility actions arrive on the main thread.
        let owner = owner, id = taskID
        return MainActor.assumeIsolated { owner?.toggleTask(id) ?? false }
    }
}

/// Where each paragraph of the last parsed text ends and which block it is,
/// with the blocks and the list identities that parse gave.
private struct NoteParseIndex {
    var length = 0
    var paragraphEnds: [Int] = []
    var paragraphBlocks: [Int] = []
    var paragraphIsTable: [Bool] = []
    var blocks: [NoteBlock] = []
    var nativeLists: [ObjectIdentifier: NoteTextList] = [:]
    var usedListIDs: Set<String> = []
    var retainedLists: [NSTextList] = []

    mutating func record(paragraphEnd: Int, block: Int, isTable: Bool) {
        paragraphEnds.append(paragraphEnd)
        paragraphBlocks.append(block)
        paragraphIsTable.append(isTable)
    }
}

@MainActor
private enum NoteAttributedDocument {
    static let defaultAttributes: [NSAttributedString.Key: Any] = [
        .font: NoteFonts.font(family: nil),
        .foregroundColor: WovenColors.noteForeground(),
    ]
    private static let defaultForegroundHex = WovenColors.documentColorHex(WovenColors.noteForeground(.labelColor))

    static func render(_ document: NoteDocument) -> NSAttributedString {
        let result = NSMutableAttributedString()
        var previousStyle: NoteParagraphStyle?
        var previousLists: [NSTextList] = []
        var nativeLists: [NoteTextList: NSTextList] = [:]
        for block in document.normalized().blocks {
            let start = result.length
            switch block {
            case .richText(let richText):
                var lists: [NSTextList] = []
                if richText.style.isList {
                    let levels = richText.list?.levels ?? []
                    lists = levels.map { level in
                        if let existing = nativeLists[level] { return existing }
                        let native = NSTextList(markerFormat: .init(rawValue: level.markerFormat),
                                                options: .init(rawValue: level.options),
                                                startingItemNumber: level.startingItemNumber)
                        nativeLists[level] = native
                        return native
                    }
                    // Consecutive items of one style are one list at the top
                    // level, as the editor keeps them; nested lists keep theirs.
                    if previousStyle == richText.style, let top = previousLists.first {
                        if let first = lists.first, let level = levels.first {
                            if first !== top, first.continues(top) {
                                nativeLists[level] = top
                                lists[0] = top
                            }
                        } else {
                            lists = [top]
                        }
                    }
                }
                let paragraph = paragraphStyle(for: richText.style, lists: lists)
                var display = richText
                if document.kind == .canvas {
                    for index in display.runs.indices {
                        display.runs[index].text = display.runs[index].text.replacingOccurrences(of: "\n", with: "\u{2028}")
                    }
                }
                append(display, paragraph: paragraph, to: result)
                previousStyle = richText.style
                previousLists = paragraph.textLists
            case .table(let table):
                append(table, to: result)
                if let definition = try? JSONEncoder().encode(table), result.length > start {
                    result.addAttribute(.noteTableDefinition, value: definition, range: NSRange(location: start, length: result.length - start))
                }
                previousStyle = nil
                previousLists = []
            }
            if document.kind == .canvas, let item = document.boardItems?[block.id],
               let data = try? JSONEncoder().encode(item), result.length > start {
                result.addAttribute(.notePageItem, value: data, range: NSRange(location: start, length: result.length - start))
                result.addAttribute(.notePageItemID, value: block.id, range: NSRange(location: start, length: result.length - start))
            }
        }
        return result
    }

    /// Keeps each paragraph one block after native edits: one identity and one
    /// style across its text, a list style exactly when it shows a list marker,
    /// and (outside Pages, which place identity themselves) no identity shared
    /// with an earlier paragraph. Joins, pastes, native list commands and undo
    /// can each leave a paragraph's characters disagreeing. Attribute-only, so
    /// it leaves the undo history's text ranges intact.
    @discardableResult
    static func normalizeParagraphs(_ storage: NSTextStorage, renewsDuplicateIDs: Bool) -> Bool {
        guard storage.length > 0 else { return false }
        let string = storage.string as NSString
        var seen = Set<String>()
        var changed = false
        var location = 0
        // Consecutive items of one style share one top-level list, as
        // rendering a saved note gives them (see `render`).
        var previousStyle: NoteParagraphStyle?
        var previousTop: NSTextList?
        var joinedLists: [ObjectIdentifier: NSTextList] = [:]
        storage.beginEditing()
        while location < storage.length {
            let paragraph = string.paragraphRange(for: NSRange(location: location, length: 0))
            defer { location = NSMaxRange(paragraph) }
            let attributes = storage.attributes(at: paragraph.location, effectiveRange: nil)
            guard attributes[.noteTableID] == nil else { previousStyle = nil; previousTop = nil; continue }
            var id = attributes[.noteBlockID] as? String ?? ""
            if id.isEmpty || (renewsDuplicateIDs && seen.contains(id)) { id = UUID().uuidString.lowercased() }
            seen.insert(id)
            var style = (attributes[.noteBlockStyle] as? String).flatMap(NoteParagraphStyle.init(rawValue:)) ?? .paragraph
            var lists = (attributes[.paragraphStyle] as? NSParagraphStyle)?.textLists ?? []
            if style.isList, lists.isEmpty { style = .paragraph }
            if !style.isList, let own = lists.last { style = NoteParagraphStyle(listMarker: own) }
            if let top = lists.first {
                var joined = joinedLists[ObjectIdentifier(top)]
                if joined == nil, previousStyle == style, let previousTop, previousTop !== top, top.continues(previousTop) {
                    joinedLists[ObjectIdentifier(top)] = previousTop
                    joined = previousTop
                }
                if let joined, joined !== top, let updated = (attributes[.paragraphStyle] as? NSParagraphStyle)?.mutableCopy() as? NSMutableParagraphStyle {
                    lists[0] = joined
                    updated.textLists = lists
                    storage.addAttribute(.paragraphStyle, value: updated, range: paragraph)
                    changed = true
                }
                previousTop = lists[0]
            } else {
                previousTop = nil
            }
            previousStyle = style
            for (key, value) in [(NSAttributedString.Key.noteBlockID, id), (.noteBlockStyle, style.rawValue)] {
                var run = NSRange()
                let current = storage.attribute(key, at: paragraph.location, longestEffectiveRange: &run, in: paragraph) as? String
                if current != value || run != paragraph {
                    storage.addAttribute(key, value: value, range: paragraph)
                    changed = true
                }
            }
        }
        storage.endEditing()
        return changed
    }

    static func parse(_ attributed: NSAttributedString, basedOn source: NoteDocument) -> NoteDocument {
        var index: NoteParseIndex?
        return parse(attributed, basedOn: source, index: &index)
    }

    /// Parses the whole text. With `index`, also records where each paragraph
    /// ends and which block it is, so the next edit can reparse only the
    /// paragraphs it touched.
    static func parse(_ attributed: NSAttributedString, basedOn source: NoteDocument, index: inout NoteParseIndex?) -> NoteDocument {
        var recorded = index == nil ? nil : NoteParseIndex()
        var tableBlocks: [String: Int] = [:]
        let sourceTables: [String: NoteTableBlock] = Dictionary(
          uniqueKeysWithValues: source.blocks.compactMap { block -> (String, NoteTableBlock)? in
            guard case .table(let table) = block else { return nil }
            return (table.id, table)
          }
        )
        let sourceLists = source.blocks.reduce(into: [String: NoteListFormatting]()) { result, block in
            if case .richText(let text) = block, let list = text.list { result[text.id] = list }
        }
        // A given index lends the list identities it already knows, so list
        // objects that undo or redo restore keep their saved identity.
        var nativeLists = index?.nativeLists ?? [:]
        var usedListIDs = Set(nativeLists.values.map(\.id))
        var retainedLists = index?.retainedLists ?? []
        var tables = sourceTables
        var emittedTables: Set<String> = []
        var seenBlockIDs: Set<String> = []
        var parsedItems: [String: BoardItem] = [:]
        var blocks: [NoteBlock] = []
        let string = attributed.string as NSString
        var location = 0
        // Enter at the beginning of a task must leave its identity, assignment
        // and outcome on its existing text, rather than on the new blank line.
        var preferredLocations: [String: Int] = [:]
        if source.kind == .canvas {
            var offset = 0
            while offset < attributed.length {
                let range = string.paragraphRange(for: NSRange(location: offset, length: 0))
                if let id = attributed.attribute(.noteBlockID, at: offset, effectiveRange: nil) as? String,
                   preferredLocations[id] == nil,
                   !string.substring(with: range).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    preferredLocations[id] = range.location
                }
                guard range.length > 0 else { break }
                offset = NSMaxRange(range)
            }
        }

        while location < max(1, attributed.length) {
            let probe = min(location, max(0, attributed.length - 1))
            let paragraphRange = string.paragraphRange(for: NSRange(location: probe, length: 0))
            let contentRange = NSRange(
                location: paragraphRange.location,
                length: max(0, paragraphRange.length - trailingNewlineLength(in: string, range: paragraphRange))
            )
            let attributes = attributed.length > 0
                ? attributed.attributes(at: probe, effectiveRange: nil)
                : defaultAttributes

            if let tableID = attributes[.noteTableID] as? String,
               var table = tables[tableID] ?? (attributes[.noteTableDefinition] as? Data).flatMap({ try? JSONDecoder().decode(NoteTableBlock.self, from: $0) }),
               table.id == tableID {
                if let rowID = attributes[.noteRowID] as? String,
                   let columnID = attributes[.noteColumnID] as? String,
                   let row = table.rows.firstIndex(where: { $0.id == rowID }),
                   let column = table.columns.firstIndex(where: { $0.id == columnID }) {
                    table.rows[row].cells[column].runs = runs(in: attributed, range: contentRange, style: .paragraph,
                                                              boldByStyle: row < table.headerRowCount)
                    // Cell fills are table metadata; a run's highlight is separate.
                    // Keep the authored fill when parsing edits in either appearance.
                    tables[tableID] = table
                }
                if emittedTables.insert(tableID).inserted { tableBlocks[tableID] = blocks.count; blocks.append(.table(table)) }
                recorded?.record(paragraphEnd: NSMaxRange(paragraphRange), block: tableBlocks[tableID] ?? blocks.count - 1, isTable: true)
                if let data = attributes[.notePageItem] as? Data,
                   let item = try? JSONDecoder().decode(BoardItem.self, from: data) { parsedItems[tableID] = item }
            } else {
                let proposedID = attributes[.noteBlockID] as? String
                let blockID = proposedID.flatMap {
                    guard source.kind != .canvas || preferredLocations[$0] == nil || preferredLocations[$0] == paragraphRange.location else { return nil }
                    return seenBlockIDs.insert($0).inserted ? $0 : nil
                }
                    ?? UUID().uuidString.lowercased()
                let rawStyle = attributes[.noteBlockStyle] as? String
                let style = rawStyle.flatMap(NoteParagraphStyle.init(rawValue:)) ?? .paragraph
                blocks.append(.richText(NoteRichTextBlock(
                    id: blockID,
                    style: style,
                    runs: runs(in: attributed, range: contentRange, style: style,
                               boldByStyle: style.headingSize != nil),
                    list: captureList(attributes[.paragraphStyle] as? NSParagraphStyle, style: style,
                                      previous: proposedID.flatMap { sourceLists[$0] },
                                      lists: &nativeLists, usedIDs: &usedListIDs, retained: &retainedLists)
                )))
                recorded?.record(paragraphEnd: NSMaxRange(paragraphRange), block: blocks.count - 1, isTable: false)
                if let data = attributes[.notePageItem] as? Data,
                   let item = try? JSONDecoder().decode(BoardItem.self, from: data) {
                    if blockID == proposedID && attributes[.notePageItemID] as? String == blockID { parsedItems[blockID] = item }
                    else if item.task != nil { parsedItems[blockID] = BoardItem(task: BoardTask()) }
                }
            }
            guard paragraphRange.length > 0 else { break }
            location = NSMaxRange(paragraphRange)
        }

        blocks = blocks.map { block in
            if source.kind == .canvas, case .richText(var text) = block {
                for index in text.runs.indices { text.runs[index].text = text.runs[index].text.replacingOccurrences(of: "\u{2028}", with: "\n") }
                return .richText(text)
            }
            guard case .table(let table) = block, let updated = tables[table.id] else { return block }
            return .table(updated)
        }
        var document = source
        document.blocks = blocks
        if source.kind == .canvas {
            parsedItems = parsedItems.filter { $0.value != BoardItem() }
            document.boardItems = parsedItems.isEmpty ? nil : parsedItems
        }
        let normalized = document.normalized()
        if var recorded {
            recorded.length = attributed.length
            recorded.blocks = normalized.blocks
            recorded.nativeLists = nativeLists
            recorded.usedListIDs = usedListIDs
            recorded.retainedLists = retainedLists
            index = recorded
        }
        return normalized
    }

    /// Reparses only the paragraphs an edit touched and keeps every other
    /// block as it was. `unchangedPrefix` and `unchangedSuffix` count the
    /// characters at each end that no edit since `index` was made has touched.
    /// Returns nil when only a full parse will do: tables, Pages, and any
    /// doubt about the boundaries.
    static func reparse(_ attributed: NSAttributedString, basedOn source: NoteDocument, index: inout NoteParseIndex,
                        unchangedPrefix: Int, unchangedSuffix: Int) -> NoteDocument? {
        let oldLength = index.length, newLength = attributed.length
        let count = index.paragraphEnds.count
        guard source.kind != .canvas, count > 0, newLength > 0, index.paragraphEnds.last == oldLength,
              index.blocks.count == (index.paragraphBlocks.last.map { $0 + 1 } ?? 0) else { return nil }
        let prefix = max(0, min(unchangedPrefix, oldLength, newLength))
        let suffix = max(0, min(unchangedSuffix, oldLength - prefix, newLength - prefix))
        let changedEnd = oldLength - suffix
        func paragraph(containing location: Int) -> Int {
            // The first paragraph ending after `location`, or the last one.
            var low = 0, high = count - 1
            while low < high {
                let middle = (low + high) / 2
                if index.paragraphEnds[middle] > location { high = middle } else { low = middle + 1 }
            }
            return low
        }
        let first = paragraph(containing: prefix)
        let last = max(first, paragraph(containing: min(changedEnd, oldLength - 1)))
        let oldStart = first == 0 ? 0 : index.paragraphEnds[first - 1]
        let newEnd = index.paragraphEnds[last] + newLength - oldLength
        let string = attributed.string as NSString
        guard newEnd > oldStart, newEnd <= newLength,
              oldStart == 0 || string.paragraphRange(for: NSRange(location: oldStart - 1, length: 0)).upperBound == oldStart,
              newEnd == newLength || string.paragraphRange(for: NSRange(location: newEnd - 1, length: 0)).upperBound == newEnd,
              !index.paragraphIsTable[first...last].contains(true),
              (first == 0 || !index.paragraphIsTable[first - 1]), (last == count - 1 || !index.paragraphIsTable[last + 1])
        else { return nil }
        let region = NSRange(location: oldStart, length: newEnd - oldStart)
        var touchesTable = false
        attributed.enumerateAttribute(.noteTableID, in: region) { value, _, stop in
            if value != nil { touchesTable = true; stop.pointee = true }
        }
        guard !touchesTable else { return nil }

        let firstBlock = index.paragraphBlocks[first], lastBlock = index.paragraphBlocks[last]
        let replaced = index.blocks[firstBlock...lastBlock]
        let sourceLists = replaced.reduce(into: [String: NoteListFormatting]()) { result, block in
            if case .richText(let text) = block, let list = text.list { result[text.id] = list }
        }
        var outside = Set<String>()
        for (offset, block) in index.blocks.enumerated() where offset < firstBlock || offset > lastBlock { outside.insert(block.id) }
        var parsed: [NoteBlock] = []
        var ends: [Int] = []
        var location = region.location
        while location < NSMaxRange(region) {
            let paragraphRange = string.paragraphRange(for: NSRange(location: location, length: 0))
            let contentRange = NSRange(
                location: paragraphRange.location,
                length: max(0, paragraphRange.length - trailingNewlineLength(in: string, range: paragraphRange))
            )
            let attributes = attributed.attributes(at: paragraphRange.location, effectiveRange: nil)
            let proposedID = attributes[.noteBlockID] as? String
            guard let blockID = proposedID, outside.insert(blockID).inserted else { return nil }
            let style = (attributes[.noteBlockStyle] as? String).flatMap(NoteParagraphStyle.init(rawValue:)) ?? .paragraph
            parsed.append(NoteBlock.richText(NoteRichTextBlock(
                id: blockID,
                style: style,
                runs: runs(in: attributed, range: contentRange, style: style, boldByStyle: style.headingSize != nil),
                list: captureList(attributes[.paragraphStyle] as? NSParagraphStyle, style: style,
                                  previous: sourceLists[blockID],
                                  lists: &index.nativeLists, usedIDs: &index.usedListIDs, retained: &index.retainedLists)
            )).normalized)
            ends.append(NSMaxRange(paragraphRange))
            guard paragraphRange.length > 0 else { return nil }
            location = NSMaxRange(paragraphRange)
        }
        guard location == NSMaxRange(region), !parsed.isEmpty else { return nil }

        let shift = newLength - oldLength
        let blockShift = parsed.count - (lastBlock - firstBlock + 1)
        index.blocks.replaceSubrange(firstBlock...lastBlock, with: parsed)
        index.paragraphEnds.replaceSubrange(first...last, with: ends)
        index.paragraphBlocks.replaceSubrange(first...last, with: (0..<parsed.count).map { firstBlock + $0 })
        index.paragraphIsTable.replaceSubrange(first...last, with: Array(repeating: false, count: parsed.count))
        for paragraph in (first + parsed.count)..<index.paragraphEnds.count {
            index.paragraphEnds[paragraph] += shift
            index.paragraphBlocks[paragraph] += blockShift
        }
        index.length = newLength
        var document = source
        document.blocks = index.blocks
        return document
    }

    private static func captureList(
        _ paragraph: NSParagraphStyle?, style: NoteParagraphStyle, previous: NoteListFormatting?,
        lists: inout [ObjectIdentifier: NoteTextList], usedIDs: inout Set<String>, retained: inout [NSTextList]
    ) -> NoteListFormatting? {
        guard let paragraph, !paragraph.textLists.isEmpty else { return nil }
        let levels = paragraph.textLists.enumerated().map { depth, native in
            let identity = ObjectIdentifier(native)
            if let existing = lists[identity] { return existing }
            // Held while its identifier keys `lists`, so it is never reused.
            retained.append(native)
            var level = NoteTextList(markerFormat: native.markerFormat.rawValue,
                                     options: native.listOptions.rawValue,
                                     startingItemNumber: native.startingItemNumber)
            if let previous, previous.levels.indices.contains(depth) {
                let old = previous.levels[depth]
                if old.markerFormat == level.markerFormat, old.options == level.options,
                   old.startingItemNumber == level.startingItemNumber, !usedIDs.contains(old.id) {
                    level.id = old.id
                }
            }
            lists[identity] = level
            usedIDs.insert(level.id)
            return level
        }
        // Only the lists are kept: indents follow from the depth, so a pasted
        // or native paragraph style never carries stray indents or tab stops.
        let canonical = paragraphStyle(for: style, lists: paragraph.textLists)
        return NoteListFormatting(levels: levels, headIndent: canonical.headIndent,
                                  firstLineHeadIndent: canonical.firstLineHeadIndent)
    }

    private static func append(_ block: NoteRichTextBlock, paragraph: NSParagraphStyle, to result: NSMutableAttributedString) {
        let base: [NSAttributedString.Key: Any] = [
            .noteBlockID: block.id,
            .noteBlockStyle: block.style.rawValue,
            .paragraphStyle: paragraph,
        ]
        if block.runs.isEmpty {
            result.append(NSAttributedString(string: "\n", attributes: base.merging(defaultAttributes) { first, _ in first }))
            return
        }
        for run in block.runs {
            let text = run.text.isEmpty && run.databaseLink != nil ? "\u{200B}" : run.text
            result.append(NSAttributedString(string: text, attributes: attributes(for: run, style: block.style).merging(base) { first, _ in first }))
        }
        result.append(NSAttributedString(string: "\n", attributes: base.merging(defaultAttributes) { first, _ in first }))
    }

    private static func append(_ table: NoteTableBlock, to result: NSMutableAttributedString) {
        let native = NSTextTable()
        native.numberOfColumns = table.columns.count
        native.collapsesBorders = true
        native.hidesEmptyCells = false
        for (rowIndex, row) in table.rows.enumerated() {
            for (columnIndex, cell) in row.cells.enumerated() {
                let cellBlock = NSTextTableBlock(
                    table: native,
                    startingRow: rowIndex,
                    rowSpan: 1,
                    startingColumn: columnIndex,
                    columnSpan: 1
                )
                cellBlock.setWidth(1, type: .absoluteValueType, for: .border)
                cellBlock.setBorderColor(.separatorColor)
                cellBlock.setWidth(7, type: .absoluteValueType, for: .padding)
                cellBlock.backgroundColor = color(from: cell.backgroundHex).map(WovenColors.noteBackground)
                    ?? (rowIndex < table.headerRowCount
                        ? WovenColors.noteBackground(.controlBackgroundColor) : .clear)
                let paragraph = NSMutableParagraphStyle()
                paragraph.textBlocks = [cellBlock]
                paragraph.paragraphSpacing = 0
                let base: [NSAttributedString.Key: Any] = [
                    .noteTableID: table.id,
                    .noteRowID: row.id,
                    .noteColumnID: table.columns[columnIndex].id,
                    .noteCellID: cell.id,
                    .paragraphStyle: paragraph,
                ]
                let runs = cell.runs.isEmpty ? [NoteTextRun(text: "\u{200B}")] : cell.runs
                for run in runs {
                    var attributes = attributes(for: run, style: .paragraph)
                    if rowIndex < table.headerRowCount {
                        let font = attributes[.font] as? NSFont ?? NoteFonts.font(family: nil)
                        attributes[.font] = NSFontManager.shared.convert(font, toHaveTrait: .boldFontMask)
                    }
                    result.append(NSAttributedString(string: run.text, attributes: attributes.merging(base) { first, _ in first }))
                }
                result.append(NSAttributedString(string: "\n", attributes: base.merging(defaultAttributes) { first, _ in first }))
            }
        }
    }

    private static func attributes(
        for run: NoteTextRun,
        style: NoteParagraphStyle
    ) -> [NSAttributedString.Key: Any] {
        let size = run.fontSize ?? style.headingSize ?? 14
        var font = NoteFonts.font(family: run.fontFamily, size: size)
        if run.bold || style.headingSize != nil {
            font = NSFontManager.shared.convert(font, toHaveTrait: .boldFontMask)
        }
        if run.italic { font = NSFontManager.shared.convert(font, toHaveTrait: .italicFontMask) }
        var attributes: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: WovenColors.noteForeground(color(from: run.foregroundHex) ?? .labelColor),
        ]
        if run.underline { attributes[.underlineStyle] = NSUnderlineStyle.single.rawValue }
        if let color = color(from: run.highlightHex) { attributes[.backgroundColor] = WovenColors.noteBackground(color) }
        if let link = run.link.flatMap(URL.init(string:)) { attributes[.link] = link }
        if let link = run.databaseLink, let encoded = try? JSONEncoder().encode(link) {
            attributes[.noteDatabaseLink] = encoded
            attributes[.noteDatabaseValueID] = run.databaseValueID
        }
        return attributes
    }

    /// The text and formatting of a paragraph's runs. What the paragraph's
    /// style already gives (the system font, the style's size, a heading's or
    /// header row's bold, the default ink) is left unset, as `attributes(for:)`
    /// reads it, so a note stays as compact as it was written.
    private static func runs(in attributed: NSAttributedString, range: NSRange,
                             style: NoteParagraphStyle, boldByStyle: Bool) -> [NoteTextRun] {
        guard range.length > 0 else { return [] }
        let defaultSize = style.headingSize ?? 14
        var result: [NoteTextRun] = []
        attributed.enumerateAttributes(in: range) { attributes, subrange, _ in
            let raw = (attributed.string as NSString).substring(with: subrange)
                .replacingOccurrences(of: "\u{200B}", with: "")
            let databaseLink = (attributes[.noteDatabaseLink] as? Data).flatMap {
                try? JSONDecoder().decode(DatabaseArtifactLink.self, from: $0)
            }
            guard !raw.isEmpty || databaseLink != nil else { return }
            let font = attributes[.font] as? NSFont ?? NoteFonts.font(family: nil)
            let traits = NSFontManager.shared.traits(of: font)
            let foreground = WovenColors.documentColorHex(attributes[.foregroundColor] as? NSColor)
            result.append(NoteTextRun(
                text: raw,
                fontFamily: font.familyName == NoteFonts.defaultFamily ? nil : font.familyName,
                fontSize: font.pointSize == defaultSize ? nil : font.pointSize,
                bold: !boldByStyle && traits.contains(.boldFontMask),
                italic: traits.contains(.italicFontMask),
                underline: (attributes[.underlineStyle] as? Int ?? 0) != 0,
                foregroundHex: foreground == defaultForegroundHex ? nil : foreground,
                highlightHex: WovenColors.documentColorHex(attributes[.backgroundColor] as? NSColor),
                link: (attributes[.link] as? URL)?.absoluteString
                    ?? attributes[.link] as? String,
                databaseLink: databaseLink,
                databaseValueID: attributes[.noteDatabaseValueID] as? String
            ))
        }
        return result
    }

    static func valueIDs(touchedBy range: NSRange, in text: NSAttributedString) -> Set<String> {
        guard text.length > 0, range.location <= text.length,
              NSMaxRange(range) <= text.length else { return [] }
        if range.length == 0 {
            guard range.location > 0, range.location < text.length,
                  let left = text.attribute(.noteDatabaseValueID, at: range.location - 1, effectiveRange: nil) as? String,
                  text.attribute(.noteDatabaseValueID, at: range.location, effectiveRange: nil) as? String == left else { return [] }
            return [left]
        }
        var result = Set<String>()
        text.enumerateAttribute(.noteDatabaseValueID, in: range) { value, _, _ in
            if let id = value as? String { result.insert(id) }
        }
        return result
    }

    /// Anchor selection in its paragraph/cell, then account for preceding values
    /// changing width. A selection inside a value remains inside that value.
    static func selectionAfterRefreshingValues(
        _ selection: NSRange, from old: NSAttributedString, to new: NSAttributedString
    ) -> NSRange {
        func range(for key: NSAttributedString.Key, id: String, in text: NSAttributedString, scope: NSRange? = nil) -> NSRange? {
            var result: NSRange?
            text.enumerateAttribute(key, in: scope ?? NSRange(location: 0, length: text.length)) { value, candidate, stop in
                guard value as? String == id else { return }
                result = candidate
                stop.pointee = true
            }
            return result
        }
        func map(_ position: Int) -> Int {
            guard old.length > 0, new.length > 0 else { return min(position, new.length) }
            let probe = min(position, old.length - 1)
            let attributes = old.attributes(at: probe, effectiveRange: nil)
            let key: NSAttributedString.Key = attributes[.noteCellID] == nil ? .noteBlockID : .noteCellID
            guard let id = attributes[key] as? String,
                  let before = range(for: key, id: id, in: old),
                  let after = range(for: key, id: id, in: new) else { return min(position, new.length) }
            var offset = position - before.location
            var inside: Int?
            old.enumerateAttribute(.noteDatabaseValueID, in: before) { value, valueRange, stop in
                guard let id = value as? String,
                      let updated = range(for: .noteDatabaseValueID, id: id, in: new, scope: after) else { return }
                if position <= valueRange.location { stop.pointee = true; return }
                if position < NSMaxRange(valueRange) {
                    inside = updated.location + min(position - valueRange.location, updated.length)
                    stop.pointee = true
                } else {
                    offset += updated.length - valueRange.length
                }
            }
            return inside ?? after.location + min(max(0, offset), after.length)
        }
        let start = min(max(0, map(selection.location)), new.length)
        let end = min(max(start, map(NSMaxRange(selection))), new.length)
        return NSRange(location: start, length: end - start)
    }

    private static func trailingNewlineLength(in string: NSString, range: NSRange) -> Int {
        guard range.length > 0 else { return 0 }
        let last = string.character(at: NSMaxRange(range) - 1)
        return last == 10 || last == 13 ? 1 : 0
    }
}

private func paragraphStyle(for style: NoteParagraphStyle, list: NSTextList? = nil) -> NSParagraphStyle {
    paragraphStyle(for: style, lists: list.map { [$0] } ?? [])
}

/// A paragraph's style. A list item's `lists` run from its outermost list to
/// its own; an empty `lists` starts a new top-level list.
private func paragraphStyle(for style: NoteParagraphStyle, lists: [NSTextList]) -> NSParagraphStyle {
    let paragraph = NSMutableParagraphStyle()
    // Items of one list sit close together, like lines, rather than a full
    // paragraph apart. A list's last item keeps that gap before what follows.
    paragraph.paragraphSpacing = style.isList ? noteListItemSpacing : style.headingSize == nil ? 8 : 10
    guard style.isList else { return paragraph }
    let levels = lists.isEmpty ? [NSTextList(style: style, depth: 0)] : lists
    paragraph.textLists = levels
    // TextKit 2 places a list's text by its depth (36 points a level); these
    // indents are what other readers of the saved formatting use.
    let depth = CGFloat(levels.count - 1)
    paragraph.headIndent = (style == .numberedList ? 28 : 22) + 36 * depth
    paragraph.firstLineHeadIndent = 6 + 36 * depth
    return paragraph
}

private let noteListItemSpacing: CGFloat = 4

/// The length of the paragraph break that ends `range`: 0 for the last
/// paragraph when the text does not end with one.
private func trailingBreakLength(_ range: NSRange, in string: NSString) -> Int {
    guard range.length > 0 else { return 0 }
    let last = string.character(at: NSMaxRange(range) - 1)
    guard last == 10 || last == 13 || last == 0x2029 else { return 0 }
    return last == 10 && range.length > 1 && string.character(at: NSMaxRange(range) - 2) == 13 ? 2 : 1
}

/// Body text's size and weight, keeping the font's family and other traits.
private func bodyFont(from font: NSFont?) -> NSFont {
    let manager = NSFontManager.shared
    return manager.convert(manager.convert(font ?? NoteFonts.font(family: nil), toSize: NoteFonts.bodySize), toNotHaveTrait: .boldFontMask)
}

private extension Array where Element == NSTextList {
    /// These lists with each parent level (every level but the item's own)
    /// replaced as `replaced` says.
    func withParents(_ replaced: [ObjectIdentifier: NSTextList]) -> [NSTextList] {
        enumerated().map { depth, list in depth < count - 1 ? replaced[ObjectIdentifier(list)] ?? list : list }
    }

    /// The same list objects, not merely equal-looking ones: two lists with
    /// one marker are still two lists.
    func isSameLists(as other: [NSTextList]) -> Bool {
        count == other.count && zip(self, other).allSatisfy { $0 === $1 }
    }
}

private extension NSTextList {
    /// Whether this list, following `other` directly, reads as the same list:
    /// the same markers, options and starting number.
    func continues(_ other: NSTextList) -> Bool {
        markerFormat == other.markerFormat && listOptions == other.listOptions
            && startingItemNumber == other.startingItemNumber
    }

    /// Markers change with depth, as in Word and Pages: • ◦ ▪ and 1. a. i.
    convenience init(style: NoteParagraphStyle, depth: Int) {
        let bullets: [NSTextList.MarkerFormat] = [.disc, .circle, .square]
        let numbers = ["{decimal}.", "{lower-alpha}.", "{lower-roman}."].map(NSTextList.MarkerFormat.init(rawValue:))
        let formats = style == .numberedList ? numbers : bullets
        self.init(markerFormat: formats[depth % formats.count], options: 0)
    }
}

private extension NoteParagraphStyle {
    var isList: Bool { self == .bulletedList || self == .numberedList }

    /// The list style a paragraph's native lists show.
    init(listMarker list: NSTextList) {
        let format = list.markerFormat.rawValue
        let ordered = ["decimal", "alpha", "roman", "octal", "hexadecimal"].contains { format.contains($0) }
        self = ordered ? .numberedList : .bulletedList
    }

    var headingSize: Double? {
        switch self {
        case .heading1: 30
        case .heading2: 25
        case .heading3: 21
        case .heading4: 18
        case .heading5: 16
        case .heading6: 14
        case .paragraph, .bulletedList, .numberedList: nil
        }
    }
}

private func color(from hex: String?) -> NSColor? {
    guard let hex else { return nil }
    let value = hex.trimmingCharacters(in: CharacterSet.alphanumerics.inverted)
    guard value.count == 6, let number = Int(value, radix: 16) else { return nil }
    return NSColor(
        red: CGFloat((number >> 16) & 0xff) / 255,
        green: CGFloat((number >> 8) & 0xff) / 255,
        blue: CGFloat(number & 0xff) / 255,
        alpha: 1
    )
}

private extension NSTextStorage {
    func range(ofNoteAttribute key: NSAttributedString.Key, value: String) -> NSRange? {
        var result: NSRange?
        enumerateAttribute(key, in: NSRange(location: 0, length: length)) { candidate, range, stop in
            guard candidate as? String == value else { return }
            result = range
            stop.pointee = true
        }
        return result
    }
}

struct NoteFormattingBar: View {
    let controller: NoteEditorController
    @State private var link = ""
    @State private var highlightColor = NoteHighlightColor.yellow
    @State private var showsLinkEditor = false

    private let fontFamilies = NoteFonts.families
    private let fontSizes = [11.0, 12, 13, 14, 16, 18, 21, 24, 30, 36]

    var body: some View {
        FlowLayout(horizontalSpacing: 6, verticalSpacing: 6) {
            Menu {
                ForEach(fontFamilies, id: \.self) { family in
                    Button(family) { controller.setFontFamily(family) }
                }
            } label: {
                NoteFormattingLabel(
                    title: controller.selectionFontFamily,
                    accessibilityLabel: "Font"
                )
            }
            .menuStyle(.button)
            .menuIndicator(.hidden)
            .buttonStyle(NoteFormattingButtonStyle())
            .fixedSize()
            .help("Font")

            Menu {
                ForEach(fontSizes, id: \.self) { size in
                    Button("\(Int(size)) pt") { controller.setFontSize(size) }
                }
            } label: {
                NoteFormattingLabel(
                    title: "\(Int(controller.selectionFontSize.rounded()))",
                    accessibilityLabel: "Font size"
                )
            }
            .menuStyle(.button)
            .menuIndicator(.hidden)
            .buttonStyle(NoteFormattingButtonStyle())
            .fixedSize()
            .help("Font size")

            formatButton("bold", help: "Bold", action: controller.toggleBold)
            formatButton("underline", help: "Underline", action: controller.toggleUnderline)
            formatButton("italic", help: "Italic", action: controller.toggleItalic)

            formatButton("highlighter", help: "Toggle highlight") {
                controller.toggleHighlight(highlightColor.nsColor)
            }

            NoteHighlightColorControl(
                color: $highlightColor,
                apply: controller.recolorSelectedHighlights
            )

            Menu {
                Button("Bulleted list", systemImage: "list.bullet") {
                    controller.toggleList(.bulletedList)
                }
                Button("Numbered list", systemImage: "list.number") {
                    controller.toggleList(.numberedList)
                }
            } label: {
                NoteFormattingLabel(
                    systemName: "list.bullet",
                    accessibilityLabel: "Lists"
                )
            }
            .menuStyle(.button)
            .menuIndicator(.hidden)
            .buttonStyle(NoteFormattingButtonStyle())
            .fixedSize()
            .help("Lists")

            Menu {
                Button("Body") { controller.setParagraphStyle(.paragraph) }
                ForEach(1...6, id: \.self) { level in
                    Button("Heading \(level)") {
                        controller.setParagraphStyle(NoteParagraphStyle.allCases[level])
                    }
                }
            } label: {
                NoteFormattingLabel(
                    systemName: "paragraphsign",
                    accessibilityLabel: "Heading and style"
                )
            }
            .menuStyle(.button)
            .menuIndicator(.hidden)
            .buttonStyle(NoteFormattingButtonStyle())
            .fixedSize()
            .help("Heading and style")

            formatButton("link", help: "Link") {
                showsLinkEditor.toggle()
            }

            if showsLinkEditor {
                HStack(spacing: 4) {
                    TextField("https://…", text: $link)
                        .textFieldStyle(.plain)
                        .frame(width: 180)
                        .onSubmit { controller.setLink(link) }
                    Button("Apply") { controller.setLink(link) }
                        .buttonStyle(.plain)
                    Button("Remove") {
                        controller.setLink(nil)
                        link = ""
                    }
                    .buttonStyle(.plain)
                }
                .font(.system(size: 12))
                .foregroundStyle(WovenPalette.mutedForeground)
                .padding(.horizontal, 10)
                .frame(height: 32)
                .background(WovenPalette.background.opacity(0.72))
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            }

            Menu {
                Button("Insert 3 × 3 Table", systemImage: "tablecells") {
                    controller.insertTable()
                }
                Divider()
                Button("Add Row") { controller.addTableRow() }
                Button("Remove Row") { controller.removeTableRow() }
                Divider()
                Button("Add Column") { controller.addTableColumn() }
                Button("Remove Column") { controller.removeTableColumn() }
                Divider()
                Button("Delete Table", role: .destructive) { controller.deleteTable() }
            } label: {
                NoteFormattingLabel(
                    systemName: "tablecells",
                    accessibilityLabel: "Tables"
                )
            }
            .menuStyle(.button)
            .menuIndicator(.hidden)
            .buttonStyle(NoteFormattingButtonStyle())
            .fixedSize()
            .help("Tables")
        }
    }

    private func formatButton(
        _ systemName: String,
        help: String,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            NoteFormattingLabel(
                systemName: systemName,
                accessibilityLabel: help
            )
        }
        .buttonStyle(NoteFormattingButtonStyle())
        .help(help)
    }
}

private enum NoteHighlightColor: String, CaseIterable, Identifiable {
    case yellow
    case green

    var id: Self { self }

    var title: String {
        switch self {
        case .yellow: "Yellow"
        case .green: "Green"
        }
    }

    var nsColor: NSColor {
        switch self {
        case .yellow:
            NSColor(srgbRed: 1, green: 0.915, blue: 0.58, alpha: 1)
        case .green:
            NSColor(srgbRed: 0.78, green: 0.84, blue: 0.81, alpha: 1)
        }
    }

    var color: Color { Color(nsColor: WovenColors.noteBackground(nsColor)) }
}

private struct NoteHighlightColorControl: View {
    @Binding var color: NoteHighlightColor
    let apply: (NSColor) -> Void

    var body: some View {
        Menu {
            ForEach(NoteHighlightColor.allCases) { option in
                Button {
                    apply(option.nsColor)
                    color = option
                } label: {
                    Label(
                        option.title,
                        systemImage: option == color ? "checkmark" : "circle"
                    )
                }
            }
        } label: {
            Circle()
                .fill(color.color)
                .overlay {
                    Circle().stroke(WovenPalette.mutedForeground.opacity(0.28), lineWidth: 1)
                }
                .frame(width: 14, height: 14)
                .padding(.horizontal, 9)
                .frame(height: 32)
                .contentShape(Rectangle())
                .accessibilityLabel("Highlight color")
        }
        .menuStyle(.button)
        .menuIndicator(.hidden)
        .buttonStyle(NoteFormattingButtonStyle())
        .fixedSize()
        .help("Highlight color")
    }
}

private struct NoteFormattingLabel: View {
    var title: String?
    let systemName: String?
    let accessibilityLabel: String

    init(
        title: String? = nil,
        systemName: String? = nil,
        accessibilityLabel: String
    ) {
        self.title = title
        self.systemName = systemName
        self.accessibilityLabel = accessibilityLabel
    }

    var body: some View {
        HStack(spacing: 5) {
            if let systemName {
                Image(systemName: systemName)
                    .font(.system(size: 14, weight: .medium))
            }
            if let title {
                Text(title)
                    .font(.system(size: 12.5, weight: .medium))
                    .lineLimit(1)
            }
        }
        .foregroundStyle(WovenPalette.mutedForeground)
        .padding(.horizontal, title == nil ? 8 : 9)
        .frame(height: 32)
        .contentShape(Rectangle())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityLabel)
    }
}

private struct NoteFormattingButtonStyle: ButtonStyle {
    @Environment(\.wovenTheme) private var theme
    @State private var hovered = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .background(configuration.isPressed || hovered ? theme.palette.themeSoft : .clear)
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            .onHover { hovered = $0 }
    }
}

