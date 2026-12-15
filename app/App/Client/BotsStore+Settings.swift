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

    func modelCatalog() async throws -> PiBotModelCatalog {
        PiBotModelCatalog(try await call("models.catalog", as: BotsWire.ModelCatalog.self))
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

    /// Returns the roles as saved.
    func setRoles(_ roles: PiBotRoles) async throws -> PiBotRoles {
        var fields: [String: JSONValue] = ["titlesReasoning": .string(roles.titlesReasoning)]
        if !roles.titles.isEmpty { fields["titles"] = .string(roles.titles) }
        return PiBotRoles(try await call("models.setRoles", fields, as: BotsWire.RolesResult.self).roles)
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
