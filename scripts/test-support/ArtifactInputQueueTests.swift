import Foundation
import WovenProtocol

/// An App document behind a slow server.
@MainActor private final class Server {
    var document = NoteDocument(kind: .html)
    var writes = 0

    func send(_ edit: ArtifactStateEdit) async throws -> ArtifactStateWriteResult {
        try await Task.sleep(for: .milliseconds(20))
        writes += 1
        let changed = try document.applyArtifactStateEdits([edit], at: "2026-01-01T00:00:00Z")
        return ArtifactStateWriteResult(noteID: "app", key: edit.key, version: document.artifactState?[edit.key]?.version ?? 0,
                                        changed: changed, revision: "", snapshot: document.artifactStateSnapshot)
    }

    func value(_ key: String) -> JSONValue? { document.artifactState?[key]?.value }
}

@main @MainActor private enum ArtifactInputQueueTests {
    static func set(_ key: String, _ value: Int64, expecting version: Int? = nil) -> ArtifactStateEdit {
        ArtifactStateEdit(action: .set, key: key, value: .integer(value), expectedVersion: version)
    }

    static func main() async throws {
        let server = Server(), queue = ArtifactInputQueue()
        // As a page posts them: all in one turn, none knowing the version the one before leaves.
        var writes: [ArtifactInputQueue.Write] = []
        for value in 1...20 { writes.append(queue.enqueue(set("app:score", Int64(value)), after: writes.last, send: server.send)) }
        let other = queue.enqueue(set("app:level", 3), after: nil, send: server.send)
        for write in writes { _ = try await write.value }
        _ = try await other.value
        precondition(server.value("app:score") == .integer(20), "The newest value is the one saved")
        precondition(server.value("app:level") == .integer(3), "Another key is saved on its own")
        precondition(server.writes == 3, "A burst is written as its first and newest values, not \(server.writes - 1) times")

        // A change posted while the newest is being written follows it, and a removal joins like a value.
        let first = queue.enqueue(set("app:score", 21, expecting: 2), after: nil, send: server.send)
        let second = queue.enqueue(set("app:score", 22, expecting: 2), after: first, send: server.send)
        _ = try await first.value
        try await Task.sleep(for: .milliseconds(5))
        let third = queue.enqueue(set("app:score", 23, expecting: 2), after: second, send: server.send)
        let removal = queue.enqueue(ArtifactStateEdit(action: .remove, key: "app:score", expectedVersion: 2), after: third, send: server.send)
        _ = try await removal.value
        precondition(server.value("app:score") == nil && server.document.artifactState?["app:score"]?.version == 5)

        // Another writer's change in between is still a conflict, not overwritten.
        let mine = queue.enqueue(set("app:level", 4, expecting: 1), after: nil, send: server.send)
        let later = queue.enqueue(set("app:level", 5, expecting: 1), after: mine) { edit in
            _ = try server.document.applyArtifactStateEdits([set("app:level", 9, expecting: 2)], at: "2026-01-01T00:00:00Z")
            return try await server.send(edit)
        }
        do {
            _ = try await later.value
            preconditionFailure("A change made elsewhere must conflict")
        } catch is ArtifactStateError {}
        precondition(server.value("app:level") == .integer(9))
        print("App input queue checks passed.")
    }
}
