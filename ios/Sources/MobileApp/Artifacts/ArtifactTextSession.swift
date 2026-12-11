import Foundation
import Observation
import WovenProtocol

/// The text of one open note: every edit made on this device, applied
/// to the document the shared `DocumentsStore` holds, which shows it at once
/// and saves it. The document owns undo; a change from elsewhere (another
/// machine, or an agent's tool) is shown as it lands and fences that history.
@MainActor @Observable final class ArtifactTextSession {
  let id: String
  let controller = MobileNoteEditorController()
  let dictation = MobileDictationEditor()
  /// Bumped on every document change, so a paragraph's view ignores a stale update.
  private(set) var generation = 0
  var selectedBlockID: String?
  /// The last edit that could not be made, until dismissed.
  var error: String?
  /// Identity of the empty paragraph offered after a final table until the user writes in it.
  let trailingParagraphID = UUID().uuidString.lowercased()
  @ObservationIgnored private unowned let documents: DocumentsStore
  /// The document as this session last wrote or saw it.
  @ObservationIgnored private var known: String?

  init(id: String, documents: DocumentsStore) {
    self.id = id
    self.documents = documents
  }

  /// The document JSON, with this device's edits applied.
  var content: String { documents.notes[id]?.content ?? "" }
  var document: NoteDocument? { decoded.document }
  var editable: Bool { decoded.editable }
  /// The document as last decoded, reused until it changes: views read it many times per keystroke.
  @ObservationIgnored private var cache: (source: String, document: NoteDocument?, editable: Bool)?
  private var decoded: (document: NoteDocument?, editable: Bool) {
    let source = content
    if let cache, cache.source == source { return (cache.document, cache.editable) }
    let value = (RichDocumentEditing.document(source),
                 RichDocumentEditing.canEdit(source))
    cache = (source, value.0, value.1)
    return value
  }

  /// Called whenever the store's document changes. A change this session did
  /// not make came from elsewhere: paragraphs show it, keeping the caret where
  /// it was, and undo no longer reaches across it.
  func observeStore() {
    let current = content
    guard current != known else { return }
    if known != nil {
      generation += 1
      controller.reset()
    }
    known = current
  }

  private func adopt(_ value: String) {
    known = value
    generation += 1
    documents.updateNote(id: id, content: value)
  }

  /// A typed edit inside one paragraph. Returns the paragraph as it now is.
  func edit(_ blockID: String, range: NSRange, replacement: String) -> (NoteRichTextBlock, Int)? {
    do {
      let before = content
      let next = try RichDocumentEditing.replacingText(in: editableContent(blockID), blockID: blockID, range: range,
                                                       replacement: replacement, attributes: controller.typingRun)
      let after = RichDocumentEditing.Caret(blockID: blockID, location: range.location + replacement.utf16.count)
      controller.expectCaret(NSRange(location: after.location, length: 0))
      controller.recordTextChange(from: before, to: next, blockID: blockID,
                                  before: .init(blockID: blockID, location: NSMaxRange(range)), after: after,
                                  apply: { [weak self] in self?.adopt($0) })
      adopt(next)
      guard let new = document?.blocks.first(where: { $0.id == blockID }), case .richText(let result) = new else { return nil }
      return (result, generation)
    } catch {
      self.error = error.localizedDescription
      return nil
    }
  }

  /// A note that ends in a table, or has no blocks, offers an empty paragraph
  /// after it. It joins the document only once the user writes in it.
  func renderedBlocks(_ document: NoteDocument) -> [NoteBlock] {
    guard editable, document.kind == .note else { return document.blocks }
    if let last = document.blocks.last, case .richText = last { return document.blocks }
    return document.blocks + [.richText(.init(id: trailingParagraphID))]
  }

  private func isOfferedParagraph(_ blockID: String) -> Bool {
    blockID == trailingParagraphID && document?.blocks.contains { $0.id == blockID } == false
  }

  /// The content an edit to `blockID` applies to, including the offered paragraph once written in.
  private func editableContent(_ blockID: String) throws -> String {
    isOfferedParagraph(blockID) ? try RichDocumentEditing.appendingParagraph(to: content, id: blockID) : content
  }

  /// The paragraph formatting applies to: the one being edited, else the first.
  private var targetBlockID: String? {
    controller.activeBlockID ?? selectedBlockID ?? document?.blocks.first?.id
  }

  func setStyle(_ style: NoteParagraphStyle) {
    guard let id = targetBlockID else { return }
    change { try RichDocumentEditing.settingStyle(in: editableContent(id), blockID: id, style: style) }
  }

  func format(_ format: RichDocumentEditing.TextFormat) {
    guard let id = targetBlockID else { return }
    if let selection = controller.selection, selection.length == 0,
       let block = document?.blocks.first(where: { $0.id == id }), case .richText(let text) = block {
      // With a caret, the format applies to what is typed next.
      var offset = 0
      let inherited = text.runs.first { run in
        defer { offset += run.text.utf16.count }
        return selection.location <= offset + run.text.utf16.count
      } ?? text.runs.last ?? NoteTextRun(text: "")
      var run = controller.typingRun ?? inherited
      switch format {
      case .bold: run.bold.toggle()
      case .italic: run.italic.toggle()
      case .underline: run.underline.toggle()
      case .highlight(let hex): run.highlightHex = hex
      case .fontFamily(let family): run.fontFamily = family
      case .fontSize(let size): run.fontSize = size
      case .link(let url):
        if let url, !["https", "http", "mailto"].contains(URL(string: url)?.scheme?.lowercased() ?? "") {
          error = "Enter an http, https or mailto link."
          return
        }
        run.link = url
      }
      controller.setTypingRun(run)
    } else {
      controller.clearTypingRun()
      let selection = controller.selection
      change { try RichDocumentEditing.formattingText(in: editableContent(id), blockID: id, range: selection, format: format) }
    }
  }

  /// Return and multi-line paste create paragraphs; the caret follows into the new block.
  /// Returns whether the whole edit was saved, so dictation reports it exactly once.
  func editParagraphs(_ blockID: String, range: NSRange, replacement: String) -> Bool {
    do {
      let typingRun = controller.typingRun
      let base = try editableContent(blockID)
      let typing = typingRun ?? RichDocumentEditing.typingFormat(in: base, blockID: blockID, at: range.location)
      let result = try RichDocumentEditing.editing(base, blockID: blockID, range: range, replacement: replacement, attributes: typingRun)
      return applyStructure(result.content, before: .init(blockID: blockID, location: NSMaxRange(range)), caret: result.caret,
                            typingRun: result.caret.blockID == blockID ? nil : typing, action: "New paragraph")
    } catch {
      self.error = error.localizedDescription
      return false
    }
  }

  func mergeBackward(_ blockID: String) {
    guard !isOfferedParagraph(blockID) else { return }
    do {
      guard let result = try RichDocumentEditing.mergingBackward(editableContent(blockID), blockID: blockID) else { return }
      applyStructure(result.content, before: .init(blockID: blockID, location: 0), caret: result.caret, typingRun: nil, action: "Delete")
    } catch {
      self.error = error.localizedDescription
    }
  }

  @discardableResult
  private func applyStructure(_ next: String, before: RichDocumentEditing.Caret, caret: RichDocumentEditing.Caret,
                              typingRun: NoteTextRun?, action: String) -> Bool {
    let current = content
    guard next != current else { return false }
    controller.recordChange(from: current, to: next, action: action, before: before, after: caret,
                            apply: { [weak self] in self?.adopt($0) })
    controller.focus(caret, typingRun: typingRun)
    selectedBlockID = caret.blockID
    adopt(next)
    return true
  }

  private func change(_ operation: () throws -> String) {
    do {
      let current = content
      let next = try operation()
      guard next != current else { return }
      controller.recordChange(from: current, to: next, apply: { [weak self] in self?.adopt($0) })
      adopt(next)
    } catch {
      self.error = error.localizedDescription
    }
  }

  /// Puts the caret at the end of the document's last paragraph, for dictation
  /// or formatting started before any text has the cursor.
  func focusEnd() {
    guard let document else { return }
    let blocks = renderedBlocks(document)
    guard let last = blocks.last(where: { if case .richText = $0 { true } else { false } }),
          case .richText(let text) = last else { return }
    controller.focus(.init(blockID: text.id, location: text.plainText.utf16.count), typingRun: nil)
  }
}
