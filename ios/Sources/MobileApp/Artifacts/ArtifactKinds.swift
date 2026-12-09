import SwiftUI
import WovenProtocol

/// Each kind's icon, as the Mac's note and app rows draw it.
struct ArtifactKindIcon: View {
  let kind: NoteArtifactKind
  var size: CGFloat = 20

  var body: some View {
    switch kind {
    case .note: LucideIcon(glyph: .fileText, size: size)
    case .html: Image(systemName: "chevron.left.forwardslash.chevron.right").font(.system(size: size * 0.75, weight: .medium))
    }
  }
}
