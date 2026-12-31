import WovenProtocol

// A channel conversation's goal, as `SessionStore` sets and clears a chat's.
extension ChannelChatStore {
    /// Sets the conversation's goal, which its channel works toward until it is met, or clears it (nil).
    func setGoal(_ goal: String?) async throws {
        guard isReady, let viewedID, let channels else { throw ClientError.notConnected }
        var fields: [String: JSONValue] = ["channelId": .string(key.channelID), "conversationId": .integer(Int64(viewedID))]
        if let goal { fields["goal"] = .string(goal) }
        if goal != nil, let machine = channels.thisMachineID { fields["fromMachine"] = .string(machine) }
        _ = try await channels.call("conversation.goal", fields)
    }

    /// Reports whether the goal was set, so the composer keeps it otherwise.
    func start(goal: String) async -> Bool {
        error = nil
        do { try await setGoal(goal) } catch {
            self.error = error.localizedDescription
            return false
        }
        return true
    }
}
