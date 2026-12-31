import Foundation

/// A note, or an app: an HTML document an agent builds.
public enum NoteArtifactKind: String, Codable, CaseIterable, Sendable {
  case note
  case html

  public var displayName: String {
    switch self {
    case .note: "Note"
    case .html: "App"
    }
  }
}
