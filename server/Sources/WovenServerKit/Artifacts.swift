import Foundation
import WovenLibrary
import WovenProtocol

/// Notes and apps. Any server writes any artifact in its own library; sync
/// carries the write to every other machine.
func registerArtifacts(_ router: inout Router, library: Library) {
  router.on(ListArtifacts.self) { request, _ in
    try await library.artifacts(includeTrashed: request.includeTrashed)
  }
  router.on(ReadArtifact.self) { request, _ in
    try await library.artifact(request.artifactID)
  }
  router.on(CreateArtifact.self) { request, _ in
    if let body = request.body { try validate(body, kind: request.kind) }
    return try await library.createArtifact(kind: request.kind, title: request.title, workspaceID: request.workspaceID,
                                            body: request.body)
  }
  router.on(WriteArtifact.self) { request, _ in
    if let body = request.body {
      try validate(body, kind: try await library.artifact(request.artifactID).artifact.kind)
    }
    let (document, replaced) = try await library.writeArtifact(request.artifactID, basedOn: request.basedOn,
                                                               title: request.title, body: request.body)
    return ArtifactWritten(document: document, replacedUnseen: replaced)
  }
  router.on(UpdateArtifact.self) { request, _ in
    let workspace: String?? = request.removeFromWorkspace == true ? .some(nil) : request.workspaceID.map { .some($0) }
    return try await library.updateArtifact(request.artifactID, title: request.title, workspaceID: workspace,
                                            pinned: request.pinned, pinOrder: request.pinOrder, trashed: request.trashed)
  }
  router.on(DeleteArtifact.self) { request, _ in
    try await library.deleteArtifact(request.artifactID)
    return Done()
  }
  router.on(ListArtifactVersions.self) { request, _ in
    try await library.artifactVersions(request.artifactID)
  }
  router.on(ReadArtifactVersion.self) { request, _ in
    try await library.artifactVersion(request.versionID)
  }
  router.on(RestoreArtifactVersion.self) { request, _ in
    try await library.restoreArtifactVersion(request.artifactID, versionID: request.versionID)
  }
  router.on(EditAppState.self) { request, _ in
    do {
      return try await library.editAppState(request.artifactID, edits: request.edits)
    } catch let error as ArtifactStateError {
      if case .conflict = error { throw ProtocolError(.conflict, error.localizedDescription) }
      throw ProtocolError(.badRequest, error.localizedDescription)
    } catch let error as NoteDocumentSafetyError {
      throw ProtocolError(.badRequest, error.localizedDescription)
    }
  }
}

/// A document is saved only when it is one this release can read whole and
/// fits the limits, so no writer can leave an artifact nobody can open.
private func validate(_ body: String, kind: NoteArtifactKind) throws {
  do {
    let document = try NoteDocument.editableDocument(from: body)
    guard document.kind == kind else { throw ProtocolError(.badRequest, "The document is not a \(kind.displayName).") }
  } catch let error as NoteDocumentSafetyError {
    throw ProtocolError(.badRequest, error.localizedDescription)
  }
}
