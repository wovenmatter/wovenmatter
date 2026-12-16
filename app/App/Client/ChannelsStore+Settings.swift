import Foundation
import WovenProtocol

/// Settings → Channels: profiles, models, channels and memory.
/// A read or change about one channel goes to its machine's server; the rest to the
/// machine that answers what every channel shares.
extension ChannelsStore {
    // MARK: Profiles and models

    func profiles() async throws -> [ChannelProfile] {
        ChannelProfile.list(try await call("profiles.list", as: ChannelsWire.ProfilesList.self))
    }

    /// The models a profile can name. Profiles are every machine's, but sign-ins and local model
    /// servers are each machine's own: the list is the settings machine's, with what only another
    /// machine that runs channels has. One that does not answer leaves its models out.
    func modelCatalog() async throws -> ChannelModelCatalog {
        guard let home = settingsMachineID else { throw ChannelsCallError.notConnected }
        var catalog = ChannelModelCatalog(try await call(on: home, "models.catalog", as: ChannelsWire.ModelCatalog.self))
        for machine in channelMachines where machine != home && state(of: machine) == .ready {
            guard let other = try? await call(on: machine, "models.catalog", as: ChannelsWire.ModelCatalog.self) else { continue }
            catalog.add(ChannelModelCatalog(other), machine: displayName(of: machine))
        }
        return catalog
    }

    /// Returns the profiles after the save.
    func saveProfile(_ draft: ChannelProfileDraft, create: Bool) async throws -> [ChannelProfile] {
        try await changeProfiles("profiles.save", ["profile": draft.wire, "create": .bool(create)])
    }

    func setDefaultProfile(id: String) async throws -> [ChannelProfile] {
        try await changeProfiles("profiles.setDefault", ["profileId": .string(id)])
    }

    func deleteProfile(id: String) async throws -> [ChannelProfile] {
        try await changeProfiles("profiles.delete", ["profileId": .string(id)])
    }

    private func changeProfiles(_ type: String, _ fields: [String: JSONValue]) async throws -> [ChannelProfile] {
        let list = ChannelProfile.list(try await call(type, fields, as: ChannelsWire.ProfilesList.self))
        await refresh()
        return list
    }

    // MARK: Channels

    /// The deleted channels of every machine whose channels run.
    func deletedChannels() async throws -> [DeletedChannel] {
        try await callEach("channels.listDeleted", as: ChannelsWire.DeletedChannelsList.self).flatMap { machine, list in
            list.channels.map { DeletedChannel(id: $0.id, name: $0.name, machineID: machine, deletedAt: ChannelsDate.parse($0.deletedAt)) }
        }
        .sorted { $0.deletedAt > $1.deletedAt }
    }

    func renameChannel(id: String, name: String) async throws {
        _ = try await call("channels.rename", ["channelId": .string(id), "name": .string(name)])
    }

    func setProfile(channelID: String, profileID: String?) async throws {
        _ = try await call("channels.setProfile", ["channelId": .string(channelID), "profileId": profileID.map(JSONValue.string) ?? .null])
    }

    func restoreChannel(_ channel: DeletedChannel) async throws {
        _ = try await call(on: channel.machineID, "channels.restore", ["channelId": .string(channel.id)])
    }

    func purgeChannel(_ channel: DeletedChannel) async throws -> ChannelPurgeResult {
        let result = try await call(on: channel.machineID, "channels.purge", ["channelId": .string(channel.id)], as: ChannelsWire.PurgeResult.self)
        return ChannelPurgeResult(environmentError: result.environment?.error)
    }

    // MARK: Memory

    /// Each call returns the channel's facts after it.
    func memory(channelID: String) async throws -> [String] {
        try await facts("memory.list", ["channelId": .string(channelID)])
    }

    func addMemory(channelID: String, text: String) async throws -> [String] {
        try await facts("memory.add", ["channelId": .string(channelID), "text": .string(text)])
    }

    func updateMemory(channelID: String, fact: String, text: String) async throws -> [String] {
        try await facts("memory.update", ["channelId": .string(channelID), "fact": .string(fact), "text": .string(text)])
    }

    func deleteMemory(channelID: String, fact: String) async throws -> [String] {
        try await facts("memory.delete", ["channelId": .string(channelID), "fact": .string(fact)])
    }

    private func facts(_ type: String, _ fields: [String: JSONValue]) async throws -> [String] {
        try await call(type, fields, as: ChannelsWire.MemoryList.self).facts
    }
}
