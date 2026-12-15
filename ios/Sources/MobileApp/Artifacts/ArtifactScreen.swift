import SwiftUI
import UIKit
import WovenProtocol

/// An artifact's page: the one listed as `artifactID`, edited in place. It
/// waits while the library is first read, and closes when the artifact is
/// trashed or deleted anywhere.
struct ArtifactPage: View {
  @Bindable var model: MobileModel
  let artifactID: String

  private var notes: [WorkspaceNoteRecord]? { model.app.workspace.workspaceOverview?.notes }
  private var record: WorkspaceNoteRecord? { notes?.first { $0.id == artifactID } }

  var body: some View {
    Group {
      if let record {
        ArtifactScreen(model: model, record: record).id(record.id)
      } else {
        // The library is still being read; the artifact shows once it is listed.
        Color.clear
      }
    }
    // Gone from the library after it was listed: trashed or deleted anywhere.
    .onChange(of: notes?.contains { $0.id == artifactID }) { was, listed in
      if was == true, listed == false { model.remove(.artifact(artifactID)) }
    }
  }
}

/// The open artifact filling the screen: the shared detail header (its
/// title, its kind, and the kind's controls), its editor, and the note's
/// count in the bottom gutter.
struct ArtifactScreen: View {
  @Bindable var model: MobileModel
  let record: WorkspaceNoteRecord
  @Environment(\.wovenTheme) private var theme
  @State private var session: ArtifactTextSession
  @State private var appHistory = ArtifactCodeHistory()
  @State private var documentCache = NoteDocumentCache()
  @State private var renaming = false
  @State private var newTitle = ""
  @State private var versionsPresented = false
  @State private var databasePresented = false
  @State private var linkEditorPresented = false
  @State private var link = ""
  @State private var showsCharacterCount = false
  @State private var keyboardVisible = false

  init(model: MobileModel, record: WorkspaceNoteRecord) {
    self.model = model
    self.record = record
    _session = State(initialValue: ArtifactTextSession(id: record.id, documents: model.app.documents))
  }

  private var documents: DocumentsStore { model.app.documents }
  private var kind: NoteArtifactKind { record.kind }
  private var content: String { documents.content(of: record) }
  private var title: String { documents.title(of: record) }

  /// The document for the App editor, as the Mac's pane binds it.
  private var document: Binding<NoteDocument> {
    Binding(
      get: { documentCache.value(noteID: record.id, source: content) },
      set: { updated in
        guard documentCache.isEditable(noteID: record.id, source: content),
              let encoded = try? documentCache.encode(updated, noteID: record.id) else { return }
        documents.updateNote(id: record.id, content: encoded)
      })
  }

  private var structuredEditable: Bool { documentCache.isEditable(noteID: record.id, source: content) }
  private var editable: Bool { kind == .note ? session.editable : structuredEditable }
  private var appCode: String? { kind == .html ? document.wrappedValue.html : nil }

  var body: some View {
    VStack(spacing: 0) {
      editor
        .frame(maxWidth: .infinity, maxHeight: .infinity)
      VStack(spacing: 0) { footer }
        .background { MobileBottomFade(fades: kind == .note) }
    }
    .mobileDetailHeader(title: title.isEmpty ? kind.untitledTitle : title, subtitle: kind.displayName) {
      ArtifactHeaderControls(model: model, record: record, session: session,
                             undo: undoState, editable: editable, hasDatabaseLinks: !databaseLinks.isEmpty,
                             versions: { versionsPresented = true }, database: { databasePresented = true },
                             editLink: editLink, rename: startRename)
        // Undo, redo, formatting and dictation continue editing the focused paragraph.
        .keepsKeyboard()
    }
    .onAppear { documents.open(record) }
    .onChange(of: record) { _, updated in documents.open(updated) }
    .onChange(of: content, initial: true) { _, _ in session.observeStore() }
    // Each change to an App's code, usually by an agent, is one undo step.
    .onChange(of: appCode) { old, new in
      if let old, let new { appHistory.observe(old: old, new: new) }
    }
    .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillShowNotification)) { _ in keyboardVisible = true }
    .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillHideNotification)) { _ in keyboardVisible = false }
    .onDisappear { session.controller.reset() }
    .alert("Rename \(kind.displayName)", isPresented: $renaming) {
      TextField(kind.untitledTitle, text: $newTitle)
        .accessibilityIdentifier("artifact-rename")
      Button("Cancel", role: .cancel) {}
      Button("Rename", action: commitRename)
    }
    .sheet(isPresented: $versionsPresented) {
      ArtifactVersionHistory(model: model, artifactID: record.id).sheetTheme(theme)
    }
    .sheet(isPresented: $databasePresented) {
      ArtifactDatabaseLinks(links: databaseLinks, snapshot: model.app.databases.snapshot).sheetTheme(theme)
    }
    .alert("Link", isPresented: $linkEditorPresented) {
      TextField("https://…", text: $link).textInputAutocapitalization(.never).autocorrectionDisabled().keyboardType(.URL)
      Button("Apply") { session.format(.link(link.trimmingCharacters(in: .whitespacesAndNewlines))) }
      Button("Cancel", role: .cancel) {}
    } message: { Text("Apply a link to the selected text.") }
  }

  @ViewBuilder private var editor: some View {
    switch kind {
    case .note:
      NoteArtifactBody(session: session)
    case .html:
      if !structuredEditable {
        ArtifactSourceView(content: content)
      } else if document.wrappedValue.html.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
        AppBuildPrompt(openChat: { model.showChat() })
      } else {
        // The device's core serves no database reads, so a Live App shows without its data here.
        PersistentArtifactView(document: document, linkedDataJSON: nil,
          savedState: documents.appState(noteID: record.id),
          currentState: { documents.appState(noteID: record.id) },
          saveState: { documents.enqueueArtifactInput(noteID: record.id, edit: $0, after: $1) },
          reportUnsaved: { documents.setArtifactInputsUnsaved(generation: $0, $1) })
        .accessibilityLabel("App")
      }
    }
  }

  /// Below the editor: an edit that could not be made, then the format bar
  /// while typing, else the note's count in its 24-point gutter.
  @ViewBuilder private var footer: some View {
    if let error = session.error {
      Button { session.error = nil } label: {
        Text(error).font(.caption).foregroundStyle(WovenPalette.danger).multilineTextAlignment(.leading)
          .frame(maxWidth: .infinity, minHeight: 32, alignment: .leading)
      }
      .buttonStyle(.plain)
      .padding(.horizontal, 20)
      .accessibilityHint("Dismisses this message")
      .accessibilityIdentifier("artifact-edit-error")
    }
    if kind == .note {
      if keyboardVisible && editable {
        NoteKeyboardBar(session: session, editLink: editLink)
      } else if let document = session.document {
        let statistics = NoteTextStatistics(document: document)
        Button { showsCharacterCount.toggle() } label: {
          Text(showsCharacterCount
               ? "\(statistics.characters.formatted()) \(statistics.characters == 1 ? "character" : "characters")"
               : "\(statistics.words.formatted()) \(statistics.words == 1 ? "word" : "words")")
            .font(.system(size: 11)).monospacedDigit()
            .padding(.horizontal, 8)
            .frame(height: 24)
            .contentShape(Rectangle())
        }
        .buttonStyle(WovenIconButtonStyle())
        .foregroundStyle(WovenPalette.mutedForeground)
        .accessibilityLabel(showsCharacterCount ? "Note character count" : "Note word count")
        .accessibilityValue(showsCharacterCount ? "\(statistics.characters)" : "\(statistics.words)")
        .accessibilityHint(showsCharacterCount ? "Show word count" : "Show character count")
        .accessibilityIdentifier("note-text-count")
        .frame(maxWidth: .infinity, alignment: .trailing)
        .padding(.horizontal, 12)
      }
    }
  }

  private var undoState: ArtifactUndo {
    switch kind {
    case .note:
      ArtifactUndo(canUndo: session.controller.canUndo, canRedo: session.controller.canRedo,
                   undo: { session.controller.undo() }, redo: { session.controller.redo() })
    case .html:
      ArtifactUndo(canUndo: appHistory.canUndo, canRedo: appHistory.canRedo,
                   undo: { restoreAppCode(appHistory.undo(current: document.wrappedValue.html)) },
                   redo: { restoreAppCode(appHistory.redo(current: document.wrappedValue.html)) })
    }
  }

  /// Restores earlier App code. Saved inputs are kept: the store merges them
  /// separately from the code.
  private func restoreAppCode(_ html: String?) {
    guard let html else { return }
    var value = document.wrappedValue
    value.html = html
    document.wrappedValue = value
  }

  /// Every database link the document holds: its own, its tables' and inline values'.
  private var databaseLinks: [DatabaseArtifactLink] {
    guard let current = session.document ?? (structuredEditable ? document.wrappedValue : nil) else { return [] }
    return [current.databaseLink].compactMap { $0 } + current.blocks.flatMap { block -> [DatabaseArtifactLink] in
      switch block {
      case .table(let table): [table.databaseLink].compactMap { $0 }
      case .richText(let text): text.runs.compactMap(\.databaseLink)
      }
    }
  }

  private func editLink() {
    link = ""
    linkEditorPresented = true
  }

  private func startRename() {
    newTitle = title
    renaming = true
  }

  /// Renames through the document, so the new title saves with its edits and
  /// shows at once.
  private func commitRename() {
    let trimmed = newTitle.trimmingCharacters(in: .whitespacesAndNewlines)
    guard trimmed != title else { return }
    documents.updateNote(id: record.id, title: trimmed)
  }
}

/// Undo and redo for whichever editor the artifact uses.
struct ArtifactUndo {
  var canUndo: Bool
  var canRedo: Bool
  var undo: () -> Void
  var redo: () -> Void
}

/// The header's trailing controls, in the style guide's order for each kind.
/// A phone shows Undo, Redo and the kind's most used control; the rest fold
/// into one ellipsis menu in the same order, with the artifact's own actions.
private struct ArtifactHeaderControls: View {
  @Bindable var model: MobileModel
  let record: WorkspaceNoteRecord
  let session: ArtifactTextSession
  let undo: ArtifactUndo
  let editable: Bool
  let hasDatabaseLinks: Bool
  let versions: () -> Void
  let database: () -> Void
  let editLink: () -> Void
  let rename: () -> Void

  var body: some View {
    HStack(spacing: 0) {
      if editable {
        Button(action: undo.undo) { Image(systemName: "arrow.uturn.backward").font(.system(size: 17)).frame(width: 44, height: 44) }
          .disabled(!undo.canUndo)
          .accessibilityLabel(record.kind == .html ? "Undo the last code change" : "Undo")
          .accessibilityIdentifier("artifact-undo")
        Button(action: undo.redo) { Image(systemName: "arrow.uturn.forward").font(.system(size: 17)).frame(width: 44, height: 44) }
          .disabled(!undo.canRedo)
          .accessibilityLabel(record.kind == .html ? "Redo the code change" : "Redo")
          .accessibilityIdentifier("artifact-redo")
      }
      primary
      Menu {
        folded
        Divider()
        artifactActions
      } label: {
        Image(systemName: "ellipsis").font(.system(size: 17, weight: .medium)).frame(width: 44, height: 44)
      }
      .accessibilityLabel("More")
      .accessibilityIdentifier("artifact-more")
    }
  }

  /// The one control kept beside Undo and Redo.
  @ViewBuilder private var primary: some View {
    switch record.kind {
    case .note:
      if editable { MobileDictationMicrophone(editor: session.dictation) }
    case .html:
      Button(action: versions) { Image(systemName: "clock.arrow.circlepath").font(.system(size: 17)).frame(width: 44, height: 44) }
        .accessibilityLabel("Version history")
        .accessibilityIdentifier("artifact-versions")
    }
  }

  /// The kind's other controls, in their order.
  @ViewBuilder private var folded: some View {
    if record.kind != .html {
      Button("Version history", systemImage: "clock.arrow.circlepath", action: versions)
    }
    Button(action: database) { Label("Database", glyph: .database) }
      .disabled(!hasDatabaseLinks)
    if editable, record.kind == .note {
      Menu {
        NoteFormatMenuItems(session: session, editLink: editLink)
      } label: { Label("Format note", systemImage: "textformat") }
    }
  }

  @ViewBuilder private var artifactActions: some View {
    Button("Rename", systemImage: "pencil", action: rename)
      .accessibilityIdentifier("artifact-rename-action")
    Button(record.isPinned ? "Unpin" : "Pin", systemImage: record.isPinned ? "pin.slash" : "pin") {
      mutate(.setPinned(!record.isPinned))
    }
    let projects = HomePlaces(model: model).projects
    if !projects.isEmpty {
      Menu {
        Button("No project") { mutate(.moveToProject(nil)) }.disabled(record.projectID == nil)
        ForEach(projects) { project in
          Button(project.name) { mutate(.moveToProject(project.id)) }.disabled(record.projectID == project.id)
        }
      } label: { Label("Move to Project", glyph: .folder) }
    }
    Button(role: .destructive) {
      mutate(.moveToTrash)
      model.remove(.artifact(record.id))
    } label: { Label("Move to Trash", glyph: .trash) }
  }

  private func mutate(_ mutation: WorkspaceNoteMutation) {
    let id = record.id
    let workspace = model.app.workspace
    Task { try? await workspace.mutateNote(id: id, mutation: mutation) }
  }
}

/// The database links an artifact holds. Linking one is done on a Mac.
private struct ArtifactDatabaseLinks: View {
  let links: [DatabaseArtifactLink]
  let snapshot: DatabasesSnapshot
  @Environment(\.dismiss) private var dismiss
  @Environment(\.wovenTheme) private var theme

  var body: some View {
    NavigationStack {
      List {
        ForEach(Array(links.enumerated()), id: \.offset) { _, link in
          VStack(alignment: .leading, spacing: 4) {
            Text(snapshot.database(sourceID: link.sourceID, databaseID: link.databaseID)?.name ?? "Database")
              .font(.body.weight(.medium))
            Text(link.sqliteQuery ?? link.relativePath).font(.system(.caption, design: .monospaced))
              .foregroundStyle(WovenPalette.mutedForeground).textSelection(.enabled)
          }
          .frame(minHeight: 44, alignment: .leading)
          .listRowBackground(theme.palette.themeWhisper)
        }
      }
      .mobilePageSurface()
      .navigationTitle("Database")
      .navigationBarTitleDisplayMode(.inline)
      .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
    }
    .presentationDetents([.medium])
  }
}
