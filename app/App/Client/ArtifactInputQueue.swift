import WovenProtocol

/// Orders the state an open App saves, one write at a time for each key. A page
/// posts every change at once, without waiting for the one before, so each is
/// based on a version the earlier write is about to replace. Here a change
/// waits for the write before it and is then based on the version that left.
/// Changes that arrive while one waits join it: only the newest value is
/// written, and all of them finish with that write.
@MainActor
final class ArtifactInputQueue {
    typealias Write = Task<ArtifactStateWriteResult, any Error>

    private final class Waiting {
        var edit: ArtifactStateEdit
        var write: Write?
        init(_ edit: ArtifactStateEdit) { self.edit = edit }
    }

    /// The change each write not yet sent will make.
    private var waiting: [Write: Waiting] = [:]

    /// `previous` is the write the same page made to the same key just before, if any.
    func enqueue(_ edit: ArtifactStateEdit, after previous: Write?,
                 send: @escaping @MainActor (ArtifactStateEdit) async throws -> ArtifactStateWriteResult) -> Write {
        guard let previous else { return Task { try await send(edit) } }
        if let next = waiting[previous], next.edit.key == edit.key {
            next.edit = edit
            return previous
        }
        let next = Waiting(edit)
        let write = Write {
            let landed = try? await previous.value
            // From here the change is on its way; a later one follows it.
            if let write = next.write { waiting[write] = nil }
            var edit = next.edit
            // A newer version the page has already seen stands. Any other
            // writer's change still differs from this one, and conflicts.
            if let landed, landed.key == edit.key, landed.version > (edit.expectedVersion ?? 0) {
                edit.expectedVersion = landed.version
            }
            return try await send(edit)
        }
        next.write = write
        waiting[write] = next
        return write
    }
}
