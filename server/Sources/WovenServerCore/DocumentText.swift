import Foundation
import WovenProtocol

/// Notes as an agent reads and writes them: plain lines.
package enum DocumentText {
  // MARK: Notes

  /// A note from plain text: `# ` to `###### ` headings, `- [ ] ` and
  /// `- [x] ` checklist items, `- ` or `* ` bullets, `1. ` numbered items,
  /// and a paragraph per other line.
  package static func note(_ text: String) -> NoteDocument {
    var blocks: [NoteBlock] = []
    for raw in text.replacingOccurrences(of: "\r\n", with: "\n").split(separator: "\n", omittingEmptySubsequences: false) {
      var line = String(raw)
      var style = NoteParagraphStyle.paragraph
      var checked: Bool?
      if let hashes = line.firstIndex(where: { $0 != "#" }), line.hasPrefix("#"),
         line[hashes] == " ", line.distance(from: line.startIndex, to: hashes) <= 6 {
        let level = line.distance(from: line.startIndex, to: hashes)
        style = [.heading1, .heading2, .heading3, .heading4, .heading5, .heading6][level - 1]
        line = String(line[line.index(after: hashes)...])
      } else if let box = ["- [ ] ", "- [x] ", "- [X] ", "* [ ] ", "* [x] ", "* [X] "].first(where: line.hasPrefix) {
        style = .checklist
        if box.contains("x") || box.contains("X") { checked = true }
        line = String(line.dropFirst(box.count))
      } else if line.hasPrefix("- ") || line.hasPrefix("* ") {
        style = .bulletedList
        line = String(line.dropFirst(2))
      } else if let dot = line.firstIndex(of: "."), dot > line.startIndex, line[..<dot].allSatisfy(\.isNumber),
                line[line.index(after: dot)...].hasPrefix(" ") {
        style = .numberedList
        line = String(line[line.index(dot, offsetBy: 2)...])
      }
      // Consecutive items of one kind are one list, numbered through.
      var list = listFormatting(style)
      if let current = list, case .richText(let previous)? = blocks.last, previous.style == style,
         let shared = previous.list?.levels.first {
        list = NoteListFormatting(levels: [shared], headIndent: current.headIndent,
                                  firstLineHeadIndent: current.firstLineHeadIndent)
      }
      blocks.append(.richText(NoteRichTextBlock(style: style, text: line, list: list, checked: checked)))
    }
    return NoteDocument(kind: .note, blocks: blocks)
  }

  /// A top-level list as the note editor saves one.
  private static func listFormatting(_ style: NoteParagraphStyle) -> NoteListFormatting? {
    switch style {
    case .bulletedList:
      NoteListFormatting(levels: [NoteTextList(markerFormat: "{disc}")], headIndent: 22, firstLineHeadIndent: 6)
    case .numberedList:
      NoteListFormatting(levels: [NoteTextList(markerFormat: "{decimal}.")], headIndent: 28, firstLineHeadIndent: 6)
    case .checklist:
      NoteListFormatting(levels: [NoteTextList(markerFormat: NoteTextList.checklistMarkerFormat)], headIndent: 22, firstLineHeadIndent: 6)
    default: nil
    }
  }

  /// A note's text in the same form `note(_:)` reads; tables as rows of cells.
  package static func text(of document: NoteDocument) -> String {
    var number = 0
    return document.blocks.map { block -> String in
      switch block {
      case .richText(let paragraph):
        let text = paragraph.plainText
        if paragraph.style != .numberedList { number = 0 }
        switch paragraph.style {
        case .heading1: return "# " + text
        case .heading2: return "## " + text
        case .heading3: return "### " + text
        case .heading4: return "#### " + text
        case .heading5: return "##### " + text
        case .heading6: return "###### " + text
        case .bulletedList: return "- " + text
        case .checklist: return (paragraph.checked == true ? "- [x] " : "- [ ] ") + text
        case .numberedList:
          number += 1
          return "\(number). " + text
        case .paragraph: return text
        }
      case .table(let table):
        number = 0
        return table.rows.map { row in "| " + row.cells.map(\.plainText).joined(separator: " | ") + " |" }
          .joined(separator: "\n")
      }
    }.joined(separator: "\n")
  }
}
