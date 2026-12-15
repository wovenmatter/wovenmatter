import Foundation
import Observation
import WovenProtocol

// Compiled by both apps: what an artifact's editor counts and remembers,
// whatever draws it.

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

/// Artifact undo steps through code changes seen while the Artifact is open,
/// usually an agent's edits. Saved inputs are not part of it.
@MainActor @Observable final class ArtifactCodeHistory {
    private var undoStack: [String] = []
    private var redoStack: [String] = []
    @ObservationIgnored private var restoring: String?
    var canUndo: Bool { !undoStack.isEmpty }
    var canRedo: Bool { !redoStack.isEmpty }

    func observe(old: String, new: String) {
        guard old != new else { return }
        if restoring == new { restoring = nil; return }
        restoring = nil
        undoStack.append(old)
        if undoStack.count > 30 { undoStack.removeFirst() }
        redoStack.removeAll()
    }

    func undo(current: String) -> String? {
        guard let previous = undoStack.popLast() else { return nil }
        redoStack.append(current); restoring = previous
        return previous
    }

    func redo(current: String) -> String? {
        guard let next = redoStack.popLast() else { return nil }
        undoStack.append(current); restoring = next
        return next
    }
}
