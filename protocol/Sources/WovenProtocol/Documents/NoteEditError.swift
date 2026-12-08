import Foundation

public enum NoteEditError: Error, Equatable, LocalizedError {
  case blockNotFound(String)
  case tableNotFound(String)
  case tableCoordinateOutOfRange
  case artifactKindMismatch

  public var errorDescription: String? {
    switch self {
    case .blockNotFound(let id): "Note block not found: \(id)"
    case .tableNotFound(let id): "Note table not found: \(id)"
    case .tableCoordinateOutOfRange: "The table row or column is out of range."
    case .artifactKindMismatch: "This operation does not match the artifact type."
    }
  }
}
