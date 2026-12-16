import Foundation
import WovenProtocol

/// Settings → Channels: profiles, models, channels and memory.
/// A read or change about one channel goes to its machine's server; the rest to the
/// machine that answers what every channel shares.
extension BotsStore {
    // MARK: Profiles and models

    func profiles() async throws -> [PiBotProfile] {
        PiBotProfile.list(try await call("profiles.list", as: BotsWire.ProfilesList.self))
    }

    /// The models a profile can name. Profiles are every machine's, but sign-ins and local model
    /// servers are each machine's own: the list is the settings machine's, with what only another
    /// machine that runs channels has. One that does not answer leaves its models out.
    func modelCatalog() async throws -> PiBotModelCatalog {
        guard let home = settingsMachineID else { throw BotsCallError.notConnected }
        var catalog = PiBotModelCatalog(try await call(on: home, "models.catalog", as: BotsWire.ModelCatalog.self))
        for machine in channelMachines where machine != home && state(of: machine) == .ready {
            guard let other = try? await call(on: machine, "models.catalog", as: BotsWire.ModelCatalog.self) else { continue }
            catalog.add(PiBotModelCatalog(other), machine: displayName(of: machine))
        }
        return catalog
    }

    /// Returns the profiles after the save.
    func saveProfile(_ draft: PiBotProfileDraft, create: Bool) async throws -> [PiBotProfile] {
        try await changeProfiles("profiles.save", ["profile": draft.wire, "create": .bool(create)])
    }

    func setDefaultProfile(id: String) async throws -> [PiBotProfile] {
        try await changeProfiles("profiles.setDefault", ["profileId": .string(id)])
    }

    func deleteProfile(id: String) async throws -> [PiBotProfile] {
        try await changeProfiles("profiles.delete", ["profileId": .string(id)])
    }

    private func changeProfiles(_ type: String, _ fields: [String: JSONValue]) async throws -> [PiBotProfile] {
        let list = PiBotProfile.list(try await call(type, fields, as: BotsWire.ProfilesList.self))
        await refresh()
        return list
    }

    // MARK: Bots

    /// The deleted channels of every machine whose channels run.
    func deletedBots() async throws -> [PiBotDeletedBot] {
        try await callEach("bots.listDeleted", as: BotsWire.DeletedBotsList.self).flatMap { machine, list in
            list.bots.map { PiBotDeletedBot(id: $0.id, name: $0.name, machineID: machine, deletedAt: BotsDate.parse($0.deletedAt)) }
        }
        .sorted { $0.deletedAt > $1.deletedAt }
    }

    func renameBot(id: String, name: String) async throws {
        _ = try await call("bots.rename", ["botId": .string(id), "name": .string(name)])
    }

    func setProfile(botID: String, profileID: String?) async throws {
        _ = try await call("bots.setProfile", ["botId": .string(botID), "profileId": profileID.map(JSONValue.string) ?? .null])
    }

    func restoreBot(_ bot: PiBotDeletedBot) async throws {
        _ = try await call(on: bot.machineID, "bots.restore", ["botId": .string(bot.id)])
    }

    func purgeBot(_ bot: PiBotDeletedBot) async throws -> PiBotPurgeResult {
        let result = try await call(on: bot.machineID, "bots.purge", ["botId": .string(bot.id)], as: BotsWire.PurgeResult.self)
        return PiBotPurgeResult(environmentError: result.environment?.error)
    }

    // MARK: Memory

    /// Each call returns the bot's facts after it.
    func memory(botID: String) async throws -> [String] {
        try await facts("memory.list", ["botId": .string(botID)])
    }

    func addMemory(botID: String, text: String) async throws -> [String] {
        try await facts("memory.add", ["botId": .string(botID), "text": .string(text)])
    }

    func updateMemory(botID: String, fact: String, text: String) async throws -> [String] {
        try await facts("memory.update", ["botId": .string(botID), "fact": .string(fact), "text": .string(text)])
    }

    func deleteMemory(botID: String, fact: String) async throws -> [String] {
        try await facts("memory.delete", ["botId": .string(botID), "fact": .string(fact)])
    }

    private func facts(_ type: String, _ fields: [String: JSONValue]) async throws -> [String] {
        try await call(type, fields, as: BotsWire.MemoryList.self).facts
    }
}
