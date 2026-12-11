import Foundation
import WovenProtocol

/// A note as a Markdown file to save, or an app as its HTML. `.document` is
/// always the document.
enum NoteExportFile {
    static func contents(of document: NoteDocument, title: String,
                         format: WorkspaceNoteExportFormat) throws -> (Data, String) {
        if format == .document {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
            return (try encoder.encode(document), "json")
        }
        switch document.kind {
        case .html:
            return (Data(document.html.utf8), "html")
        case .note:
            let body = document.blocks.map { block -> String in
                switch block {
                case .richText(let text):
                    let prefix: String = switch text.style {
                    case .paragraph: ""
                    case .heading1: "# "
                    case .heading2: "## "
                    case .heading3: "### "
                    case .heading4: "#### "
                    case .heading5: "##### "
                    case .heading6: "###### "
                    case .bulletedList: "- "
                    case .numberedList: "1. "
                    case .checklist: text.checked == true ? "- [x] " : "- [ ] "
                    }
                    return prefix + text.runs.map { run in
                        var value = markdown(run.text)
                        if run.bold { value = "**" + value + "**" }
                        if run.italic { value = "*" + value + "*" }
                        if let link = run.link, !link.isEmpty,
                           let destination = link.addingPercentEncoding(withAllowedCharacters: CharacterSet.urlFragmentAllowed
                               .subtracting(CharacterSet(charactersIn: "()<>\" \t\r\n\\"))) {
                            value = "[" + value + "](" + destination + ")"
                        }
                        return value
                    }.joined()
                case .table(let table):
                    let rows = table.rows.map { $0.cells.map { markdown($0.plainText).replacingOccurrences(of: "\n", with: "<br>") } }
                    let columns = table.columns.count
                    let header = table.headerRowCount > 0 ? rows.first ?? [] : Array(repeating: "", count: columns)
                    let body = table.headerRowCount > 0 ? Array(rows.dropFirst()) : rows
                    func row(_ cells: [String]) -> String { "| " + cells.joined(separator: " | ") + " |" }
                    return ([row(header), row(Array(repeating: "---", count: columns))] + body.map(row)).joined(separator: "\n")
                }
            }.joined(separator: "\n\n")
            return (Data(("# " + markdown(title) + "\n\n" + body + "\n").utf8), "md")
        }
    }

    /// A title reduced to a file name; "Note" when nothing usable remains.
    static func basename(_ title: String) -> String {
        let clean = title.components(separatedBy: CharacterSet(charactersIn: "/:\\").union(.controlCharacters))
            .joined(separator: "-")
            .trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: ".")))
        let name = String(clean.prefix(100))
        return name.isEmpty ? "Note" : name
    }

    private static func markdown(_ value: String) -> String {
        var result = ""
        for character in value {
            if "\\`*_{}[]<>#|".contains(character) { result.append("\\") }
            result.append(character)
        }
        return result
    }
}
