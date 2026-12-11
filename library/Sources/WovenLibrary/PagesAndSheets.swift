import Foundation
import WovenProtocol

// Pages and sheets from earlier releases, which become notes when the library opens.

extension Schema {
  /// Turns each page and sheet, and each of their saved versions, into a note. Notes have
  /// no pictures, so a page's become an app beside it. The rows keep their ids and stamps,
  /// so every library makes the same notes whatever it had synced. One that cannot be read
  /// is left as it is.
  static func convertPagesAndSheets(_ connection: Connection) throws {
    let filter = "kind IN ('canvas', 'spreadsheet') AND deleted = 0"
    let found = try ["artifacts", "artifact_versions"].map { table in
      (table, try connection.query("SELECT id FROM \(table) WHERE \(filter) ORDER BY changed, id").compactMap { $0.text("id") })
    }
    guard found.contains(where: { !$0.1.isEmpty }) else { return }
    try connection.transaction {
      let titles = Dictionary(try connection.query("SELECT id, title FROM artifacts WHERE deleted = 0").map {
        ($0.text("id") ?? "", $0.text("title") ?? "")
      }, uniquingKeysWith: { first, _ in first })
      var counter = try connection.query("SELECT changed FROM this_machine").first?.integer("changed") ?? 0
      for (table, ids) in found {
        for id in ids {
          guard let row = try connection.query("SELECT * FROM \(table) WHERE id = ?", [.text(id)]).first else { continue }
          let title = row.text("title") ?? ""
          let pictures = "Images from \(title.isEmpty ? "Untitled" : title)"
          guard let old = EarlierDocument(row.text("body") ?? ""),
                let body = try? old.note(id: id, pictures: pictures, titles: titles).encoded(),
                (try? NoteDocument.editableDocument(from: body)) != nil else { continue }
          try connection.run("UPDATE \(table) SET kind = 'note', body = ?, preview = ? WHERE id = ?",
                             [.text(body), .text(Library.preview(body)), .text(id)])
          guard table == "artifacts", let html = old.picturesHTML else { continue }
          let app = try NoteDocument(kind: .html, blocks: [.richText(NoteRichTextBlock(id: "\(id)-images-text"))], html: html).encoded()
          // A counter of its own, so no page another machine pulls ends between two rows that share one.
          counter += 1
          try connection.run("""
            INSERT OR IGNORE INTO artifacts (id, stamp, changed, kind, title, project_id, body, trashed, created_at, seen)
            SELECT ?, stamp, ?, 'html', ?, project_id, ?, trashed, created_at, seen FROM artifacts WHERE id = ?
            """, [.text("\(id)-images"), .integer(counter), .text(pictures), .text(app), .text(id)])
        }
      }
      try connection.run("UPDATE this_machine SET changed = ?", [.integer(counter)])
    }
  }
}

/// What a page or sheet of an earlier release holds that its note keeps.
private struct EarlierDocument: Decodable {
  struct Image: Decodable { var mediaType: String; var data: String; var alt: String? }
  struct Placement: Decodable {
    var x: Double?, y: Double?
    /// The artifact a block embeds.
    var assetID: String?
    var title: String?
    var sectionID: String?
    var image: Image?
  }
  struct Section: Decodable { var id: String; var title: String; var x: Double; var y: Double }
  struct Node: Decodable { var isSection: Bool? }
  struct Assignee: Decodable { var kind: String?; var name: String?; var state: String? }
  struct Task: Decodable { var status: String?; var outcome: String?; var details: String?; var assignees: [Assignee]? }
  struct Item: Decodable { var task: Task? }

  var kind: String?
  var blocks: [NoteBlock]?
  var databaseLink: DatabaseArtifactLink?
  var canvas: [String: Placement]?
  var canvasSections: [Section]?
  /// Nil for a page whose blocks are still laid out by position.
  var pageNodes: [String: Node]?
  var boardPurpose: String?
  var boardItems: [String: Item]?

  /// Nil when the body is not a document. A body never written is an empty one.
  init?(_ body: String) {
    let text = body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "{}" : body
    guard let document = try? JSONDecoder().decode(Self.self, from: Data(text.utf8)) else { return nil }
    self = document
  }

  /// The same writing as a note, in reading order. `pictures` is the title of the app its images go to.
  func note(id: String, pictures: String, titles: [String: String]) -> NoteDocument {
    var result: [NoteBlock] = []
    func add(_ id: String, _ text: String, _ style: NoteParagraphStyle = .paragraph) {
      for (index, line) in text.split(whereSeparator: \.isNewline).enumerated() {
        result.append(.richText(NoteRichTextBlock(id: index == 0 ? id : "\(id)-\(index)", style: style, text: String(line))))
      }
    }
    add("\(id)-purpose", boardPurpose ?? "")
    for entry in ordered {
      guard let block = entry.block else {
        add("\(entry.id)-section", entry.heading, .heading2)
        continue
      }
      let placement = canvas?[block.id]
      let task = boardItems?[block.id]?.task
      var title = placement?.title ?? ""
      if let assetID = placement?.assetID {
        if title.isEmpty { title = titles[assetID] ?? "" }
        add("\(block.id)-title", "\(task.map(Self.mark) ?? "")Embedded: \(title.isEmpty ? "Untitled" : title)")
      } else if let image = placement?.image {
        add("\(block.id)-title", "Image\(image.alt.flatMap { $0.isEmpty ? nil : ": \($0)" } ?? "") (in the app “\(pictures)”)")
      } else {
        add("\(block.id)-title", title, .heading3)
      }
      switch block {
      case .richText(var text):
        if placement?.assetID == nil, let task {
          text.runs.insert(NoteTextRun(text: Self.mark(task)), at: 0)
          if let status = ["doing": " (In progress)", "blocked": " (Needs input)"][task.status ?? ""] {
            text.runs.append(NoteTextRun(text: status))
          }
        }
        if pageNodes?[block.id]?.isSection == true, text.style == .paragraph { text.style = .heading2 }
        // What stood for an image, an embed or a titled card has no text of its own.
        if placement?.assetID != nil || placement?.image != nil || !title.isEmpty, text.plainText.isEmpty { break }
        result.append(.richText(text))
      case .table(let table):
        result.append(.table(kind == "spreadsheet" ? Self.trimmed(table) : table))
      }
      if let task {
        let names = (task.assignees ?? []).filter { $0.state != "stopped" }.map { $0.kind == "user" ? "you" : $0.name ?? "" }
        add("\(block.id)-assignees", names.isEmpty ? "" : "Assigned to \(names.joined(separator: ", "))")
        add("\(block.id)-details", task.details ?? "")
        add("\(block.id)-outcome", task.outcome ?? "")
      }
    }
    if result.isEmpty { result = [.richText(NoteRichTextBlock(id: "\(id)-text"))] }
    return NoteDocument(kind: .note, blocks: result, databaseLink: databaseLink)
  }

  /// Every image on the page as one HTML document, or nil when it has none.
  var picturesHTML: String? {
    let images = (blocks ?? []).compactMap { canvas?[$0.id]?.image }
      .filter { ["image/png", "image/jpeg", "image/gif"].contains($0.mediaType) }
    guard !images.isEmpty else { return nil }
    return images.compactMap { image -> String? in
      guard let data = Data(base64Encoded: image.data) else { return nil }
      let alt = [("&", "&amp;"), ("<", "&lt;"), ("\"", "&quot;")]
        .reduce(image.alt ?? "") { $0.replacingOccurrences(of: $1.0, with: $1.1) }
      return "<p><img src=\"data:\(image.mediaType);base64,\(data.base64EncodedString())\" alt=\"\(alt)\" style=\"max-width: 100%\"><br>\(alt)</p>"
    }.joined(separator: "\n")
  }

  private typealias Entry = (id: String, heading: String, block: NoteBlock?)

  /// The blocks in reading order. A page last saved when pages were boards has them by
  /// position, within titled sections.
  private var ordered: [Entry] {
    let blocks = blocks ?? []
    guard pageNodes == nil, canvas != nil || canvasSections != nil else { return blocks.map { ($0.id, "", $0) } }
    typealias Placed = (y: Double, x: Double, entry: Entry)
    func sorted(_ items: [Placed]) -> [Placed] {
      items.sorted { ($0.y, $0.x, $0.entry.id) < ($1.y, $1.x, $1.entry.id) }
    }
    let sections = canvasSections ?? []
    let sectionIDs = Set(sections.map(\.id))
    var roots: [Placed] = sections.map { ($0.y, $0.x, ($0.id, $0.title, nil)) }
    var members: [String: [Placed]] = [:]
    for (index, block) in blocks.enumerated() {
      let placement = canvas?[block.id]
      // A card that was never placed sat in a grid five across.
      let card: Placed = (placement?.y ?? 24 + Double(index / 5) * 332, placement?.x ?? 24 + Double(index % 5) * 392,
                          (block.id, "", block))
      if let section = placement?.sectionID, sectionIDs.contains(section) {
        members[section, default: []].append(card)
      } else {
        roots.append(card)
      }
    }
    return sorted(roots).flatMap { [$0.entry] + ($0.entry.block == nil ? sorted(members[$0.entry.id] ?? []).map(\.entry) : []) }
  }

  private static func mark(_ task: Task) -> String { task.status == "done" ? "☑ " : "☐ " }

  /// A sheet's table without the empty rows and columns at its end.
  private static func trimmed(_ table: NoteTableBlock) -> NoteTableBlock {
    func used(_ cell: NoteTableCell) -> Bool { !cell.runs.allSatisfy { $0.text.isEmpty && $0.databaseLink == nil } || cell.backgroundHex != nil }
    var copy = table
    let rows = max(1, table.headerRowCount, (table.rows.lastIndex { $0.cells.contains(where: used) } ?? 0) + 1)
    let columns = max(1, (table.rows.compactMap { $0.cells.lastIndex(where: used) }.max() ?? 0) + 1)
    copy.rows = table.rows.prefix(rows).map { NoteTableRow(id: $0.id, cells: Array($0.cells.prefix(columns))) }
    copy.columns = Array(table.columns.prefix(columns))
    return copy
  }
}
