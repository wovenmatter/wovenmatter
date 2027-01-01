import Foundation
import Testing
import WovenProtocol

/// Every example the channels runtime writes from `channels/src/protocol.ts` decodes
/// with the `ChannelsWire` type the UI reads it with and encodes back to the same
/// JSON, so a field the Swift copy misses or lacks fails here. A fixture with
/// no entry below fails too, so a new shape is never left unchecked.
@Test
func everyChannelsWireFixtureDecodesWithItsSwiftType() throws {
  let fixtures = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    .appendingPathComponent("channels/test/fixtures/wire.json")
  let entries = try JSONDecoder().decode([String: JSONValue].self, from: Data(contentsOf: fixtures))
  #expect(!entries.isEmpty)
  for (name, value) in entries.sorted(by: { $0.key < $1.key }) {
    if name.hasPrefix("host.") || unread.contains(name) { continue }
    do {
      let data = try JSONEncoder().encode(value)
      guard let type = shape(name) else {
        Issue.record("No ChannelsWire type for the fixture \(name)")
        continue
      }
      let decoded = try JSONDecoder().decode(type, from: data)
      let encoded = try JSONDecoder().decode(JSONValue.self, from: JSONEncoder().encode(decoded))
      #expect(normalized(encoded) == normalized(value), "\(name) does not encode back to its fixture")
    } catch {
      Issue.record("\(name): \(error)")
    }
  }
}

/// Shapes and replies the UI never reads: acknowledgements, and what only the
/// server or other clients use.
private let unread: Set<String> = [
  "AccountsSummary", "reply.settings.accounts", "reply.account.notes", "reply.account.setNotes",
  "reply.channels.delete", "reply.channels.rename", "reply.channels.restore",
  "reply.channels.setProfile",
  "reply.channels.suspend", "reply.channels.resume", "reply.channels.export", "reply.channels.import", "reply.channels.remove",
  "reply.settings.changed", "reply.message.fromChannel",
  "reply.thread.setPinned", "reply.thread.delete", "reply.thread.setTitle", "reply.onboarding.setMainModel",
  "reply.conversation.abort", "reply.conversation.goal", "reply.conversation.close",
  "reply.message.send", "reply.message.send.duplicate", "reply.message.send.waiting",
  "reply.tools.refresh", "reply.localServers.changed", "reply.models.setContextWindow",
]

/// The Swift type the UI decodes a fixture with: a named shape, a push
/// (`message.<type>`, `message.event.<kind>`), or a reply (`reply.<request>`).
private func shape(_ name: String) -> (any Codable.Type)? {
  if name.hasPrefix("message.") { return ChannelsWire.Message.self }
  let types: [String: any Codable.Type] = [
    "ChannelSummary": ChannelsWire.ChannelSummary.self,
    "DeletedChannelSummary": ChannelsWire.DeletedChannelSummary.self,
    "ThreadSummary": ChannelsWire.ThreadSummary.self,
    "ConversationSnapshot": ChannelsWire.ConversationSnapshot.self,
    "DisplayEntry": ChannelsWire.DisplayEntry.self,
    "ProfilesList": ChannelsWire.ProfilesList.self,
    "OnboardingStatus": ChannelsWire.OnboardingStatus.self,
    "ModelCatalog": ChannelsWire.ModelCatalog.self,
    "reply.channels.list": ChannelsWire.ChannelsList.self,
    "reply.channels.listDeleted": ChannelsWire.DeletedChannelsList.self,
    "reply.channels.create": ChannelsWire.ChannelResult.self,
    "reply.channels.purge": ChannelsWire.PurgeResult.self,
    "reply.threads.list": ChannelsWire.ThreadsList.self,
    "reply.thread.fork": ChannelsWire.ThreadResult.self,
    "reply.conversation.history": ChannelsWire.ConversationHistory.self,
    "reply.conversation.open": ChannelsWire.ConversationSnapshot.self,
    "reply.memory.list": ChannelsWire.MemoryList.self,
    "reply.memory.add": ChannelsWire.MemoryList.self,
    "reply.memory.update": ChannelsWire.MemoryList.self,
    "reply.memory.delete": ChannelsWire.MemoryList.self,
    "reply.profiles.list": ChannelsWire.ProfilesList.self,
    "reply.profiles.save": ChannelsWire.ProfilesList.self,
    "reply.profiles.delete": ChannelsWire.ProfilesList.self,
    "reply.profiles.setDefault": ChannelsWire.ProfilesList.self,
    "reply.models.catalog": ChannelsWire.ModelCatalog.self,
    "reply.onboarding.status": ChannelsWire.OnboardingStatus.self,
    "reply.runs.list": ChannelsWire.RunsList.self,
    "reply.user.get": ChannelsWire.UserName.self,
    "reply.user.setName": ChannelsWire.UserName.self,
  ]
  return types[name]
}

/// Numbers compared by value: `3` and `3.0` are the same number.
private func normalized(_ value: JSONValue) -> JSONValue {
  switch value {
  case .integer(let number): .double(Double(number))
  case .array(let values): .array(values.map(normalized))
  case .object(let fields): .object(fields.mapValues(normalized))
  default: value
  }
}
