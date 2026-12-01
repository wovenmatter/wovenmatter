import Foundation
import Observation
import WovenProtocol

/// Scheduled tasks from this Mac's library, with last-run state from each owner.
@MainActor
@Observable
final class ScheduledTasksStore {
    private(set) var tasks: [ScheduleEntry] = []
    private(set) var mutationError: String?
    private(set) var isSaving = false

    @ObservationIgnored private weak var server: ServerConnection?
    @ObservationIgnored private weak var workspace: WorkspaceStore?

    func attach(_ server: ServerConnection, workspace: WorkspaceStore) {
        self.server = server
        self.workspace = workspace
    }

    func clearMutationError() {
        mutationError = nil
    }

    func reload() async {
        guard let server, server.isConnected, let listed = try? await server.call(ListSchedules()) else { return }
        var tasks = listed.filter { $0.kind == .task }
        let here = server.remote?.machine.id
        for machineID in Set(tasks.map(\.machineID)) where machineID != here {
            guard let owner = try? workspace?.server(for: machineID), owner.isConnected,
                  let theirs = try? await owner.call(ListSchedules()) else { continue }
            let states = Dictionary(theirs.filter { $0.machineID == machineID }.map { ($0.id, $0.state) }, uniquingKeysWith: { $1 })
            for index in tasks.indices where tasks[index].machineID == machineID {
                tasks[index].state = states[tasks[index].id] ?? nil
            }
        }
        if tasks != self.tasks { self.tasks = tasks }
    }

    /// The models, thinking levels and permission modes the task's runtime offers on its machine.
    func taskOptions(for runtime: AgentRuntimeKind, machineID: String?) async throws -> SessionSettings {
        guard let workspace else { throw ClientError.notConnected }
        guard let configuration = try await workspace.server(for: machineID).call(GetRuntimeConfiguration(runtime: runtime.runtime)) else {
            throw RuntimeOptionsUnknown(runtime: runtime)
        }
        func metadata(_ options: [SessionOption]) -> [String: SessionOptionMetadata] {
            Dictionary(options.map { ($0.id, SessionOptionMetadata(name: $0.name, description: $0.detail)) },
                       uniquingKeysWith: { first, _ in first })
        }
        return SessionSettings(
            model: configuration.model, thinking: configuration.thinking, permission: configuration.permission,
            modelOptions: configuration.models.map(\.id), thinkingLevels: configuration.thinkingLevels.map(\.id),
            permissionOptions: configuration.permissionModes.map(\.id),
            modelOptionMetadata: metadata(configuration.models),
            thinkingOptionMetadata: metadata(configuration.thinkingLevels),
            permissionOptionMetadata: metadata(configuration.permissionModes))
    }

    func save(_ draft: ScheduleDraft, entry: ScheduleEntry?, detachingFirstOccurrence: Bool) async -> Bool {
        var draft = draft
        draft.details = draft.details.trimmingCharacters(in: .whitespacesAndNewlines)
        if draft.machineID.isEmpty { draft.machineID = server?.remote?.machine.id ?? "" }
        guard !draft.machineID.isEmpty else {
            mutationError = ClientError.notConnected.localizedDescription
            return false
        }

        let moving = entry.map { $0.machineID != draft.machineID } ?? false
        if detachingFirstOccurrence {
            draft.sessionID = nil
            draft.excluded = []
            draft.enabled = true
        } else if moving || entry?.draft.runtime != draft.runtime {
            draft.sessionID = nil
        }

        return await mutate {
            let target = try owner(draft.machineID)
            if let entry, moving || detachingFirstOccurrence {
                let previousOwner = try self.owner(entry.machineID)
                _ = try await target.call(SaveSchedule(draft: draft))
                _ = try await previousOwner.call(DeleteSchedule(id: entry.id, occurrence: detachingFirstOccurrence ? 0 : nil))
            } else {
                _ = try await target.call(SaveSchedule(id: entry?.id, draft: draft))
            }
        }
    }

    func delete(_ entry: ScheduleEntry, firstOccurrenceOnly: Bool) async -> Bool {
        await mutate {
            _ = try await owner(entry.machineID).call(DeleteSchedule(id: entry.id, occurrence: firstOccurrenceOnly ? 0 : nil))
        }
    }

    private func mutate(_ operation: () async throws -> Void) async -> Bool {
        guard !isSaving else { return false }
        isSaving = true
        defer { isSaving = false }
        do {
            try await operation()
            mutationError = nil
        } catch {
            mutationError = error.localizedDescription
        }
        await reload()
        return mutationError == nil
    }

    private func owner(_ machineID: String) throws -> ServerConnection {
        guard let workspace else { throw ClientError.notConnected }
        return try workspace.server(for: machineID)
    }
}
