import Foundation
import WovenLibrary
import WovenProtocol

// The sidebar's channel groups, for agents: the synced setting `channels.layout`, which the
// app draws and edits too. Every machine's library holds it and every channel's row, so these
// run on the caller's server alone, with no window, and for a channel whose machine is away.

private let groupedChannel = Shape(["id": Field.string, "name": Field.string, "machineID": Field.string], required: ["id"])
private let listedGroup = Shape(["id": Field.string, "name": Field.string, "channels": Field.list(groupedChannel)],
                                required: ["id", "name", "channels"])
private let groupsShape = Shape(["groups": Field.list(listedGroup), "ungrouped": Field.list(groupedChannel)],
                                required: ["groups", "ungrouped"])
/// The group a change made or changed, with its channels now.
private let groupShape = Shape(["groupID": Field.string, "name": Field.string, "channels": Field.list(groupedChannel)],
                               required: ["groupID", "name", "channels"])
/// Where a channel is now: without `groupID` it is in no group.
private let placedShape = Shape(["channelID": Field.string, "name": Field.string, "groupID": Field.string, "groupName": Field.string],
                                required: ["channelID", "name"])
/// The group removed, and the channels it had, which are in no group now.
private let removedShape = Shape(["groupID": Field.string, "name": Field.string, "ungrouped": Field.list(groupedChannel)],
                                 required: ["groupID", "name", "ungrouped"])

/// The longest name the sidebar takes.
private let longestGroupName = 80

let channelGroupTools: [WovenTool] = [
  WovenTool(
    name: "list_channel_groups",
    description: "The sidebar's channel groups in order, each with its id, name and `channels`, and the `ungrouped` channels, which the sidebar shows above them.\nCovers the channels of every machine, each with its id, name and the machine it runs on.",
    input: schema([:]),
    output: groupsShape.schema,
    readOnly: true,
    run: { call in
      let (layout, saved) = try await call.tools.library.channelsLayout()
      let channels = layout.ordered(saved.filter { !$0.trashed })
      return groupsShape.result([
        "groups": .array(layout.groups.map { group in
          listedGroup(["id": .string(group.id), "name": .string(group.name), "channels": members(of: group, in: layout, channels)])
        }),
        "ungrouped": .array(channels.filter { layout.group(of: $0.id) == nil }.map(shown)),
      ])
    }),
  WovenTool(
    name: "set_channel_group",
    description: "Move a channel, on any machine, to a sidebar group, or with `ungroup` out of its group, when the person asks.\nGive exactly one of `groupID` and `ungroup`. To put it with other channels, use the id of the group `list_channel_groups` shows them in. Only its group changes: not its machine, its chats or the other channels.",
    input: schema(["channelID": text("The channel, by its id from `list_channel_groups`."),
                   "groupID": text("The group to move it to, by its id from `list_channel_groups`."),
                   "ungroup": flag("Leave it in no group.")], required: ["channelID"]),
    output: placedShape.schema,
    groups: [.sessions],
    run: { call in
      let channelID = try call.arguments.string("channelID")
      let ungroup = call.arguments.bool("ungroup") == true
      // Neither, or a `groupID` that is not an id, never ungroups the channel.
      let given = call.arguments["groupID"].map { $0 != .null } ?? false
      guard given != ungroup else { throw ToolFailure("Give either `groupID` or `ungroup`.") }
      let groupID = ungroup ? nil : try call.arguments.string("groupID")
      return try await call.tools.library.changeChannelsLayout { layout, channels in
        let channel = try find(channelID, in: channels)
        let group = try groupID.map { layout.groups[try position(of: $0, in: layout)] }
        layout.groupOf[channel.id] = group?.id
        return placedShape.result(["channelID": .string(channel.id), "name": .string(channel.name),
                                   "groupID": (group?.id).map(JSONValue.string), "groupName": (group?.name).map(JSONValue.string)])
      }
    }),
  WovenTool(
    name: "create_channel_group",
    description: "Create a sidebar group for channels, after the others, when the person asks; returns its `groupID`.\n`channelIDs` moves those channels into it, out of any group they are in.",
    input: schema(["name": text("Its name (1-80 characters), which no other group has."),
                   "channelIDs": .object(["type": .string("array"), "items": .object(["type": .string("string")]),
                                          "description": .string("Channels to move into it, by id.")])], required: ["name"]),
    output: groupShape.schema,
    groups: [.sessions],
    run: { call in
      let name = try groupName(call.arguments)
      let channelIDs = try ids(call.arguments["channelIDs"])
      return try await call.tools.library.changeChannelsLayout { layout, channels in
        try checkUnused(name, by: nil, in: layout)
        let group = ChannelsLayout.Group(id: UUID().uuidString.lowercased(), name: name)
        layout.groups.append(group)
        for id in channelIDs { layout.groupOf[try find(id, in: channels).id] = group.id }
        return changed(group, in: layout, channels)
      }
    }),
  WovenTool(
    name: "rename_channel_group",
    description: "Rename a sidebar group of channels, when the person asks. Its channels and its place stay.",
    input: schema(["groupID": text("The group, by its id from `list_channel_groups`."),
                   "name": text("The new name (1-80 characters), which no other group has.")], required: ["groupID", "name"]),
    output: groupShape.schema,
    groups: [.sessions],
    run: { call in
      let groupID = try call.arguments.string("groupID")
      let name = try groupName(call.arguments)
      return try await call.tools.library.changeChannelsLayout { layout, channels in
        let index = try position(of: groupID, in: layout)
        try checkUnused(name, by: groupID, in: layout)
        layout.groups[index].name = name
        return changed(layout.groups[index], in: layout, channels)
      }
    }),
  WovenTool(
    name: "remove_channel_group",
    description: "Remove a sidebar group of channels. Its channels are not deleted: they stay as they are, in no group, and are returned as `ungrouped`.\nConfirm with the person first unless they asked for this change.",
    input: schema(["groupID": text("The group, by its id from `list_channel_groups`.")], required: ["groupID"]),
    output: removedShape.schema,
    groups: [.sessions],
    run: { call in
      let groupID = try call.arguments.string("groupID")
      return try await call.tools.library.changeChannelsLayout { layout, channels in
        let group = layout.groups[try position(of: groupID, in: layout)]
        let had = members(of: group, in: layout, layout.ordered(channels.filter { !$0.trashed }))
        layout.groups.removeAll { $0.id == groupID }
        layout.groupOf = layout.groupOf.filter { $0.value != groupID }
        return removedShape.result(["groupID": .string(group.id), "name": .string(group.name), "ungrouped": had])
      }
    }),
]

private func shown(_ channel: SavedChannel) -> JSONValue {
  groupedChannel(["id": .string(channel.id), "name": .string(channel.name), "machineID": .string(channel.hostMachineID)])
}

/// The group's channels, of `channels` in the sidebar's order.
private func members(of group: ChannelsLayout.Group, in layout: ChannelsLayout, _ channels: [SavedChannel]) -> JSONValue {
  .array(channels.filter { layout.group(of: $0.id)?.id == group.id }.map(shown))
}

private func changed(_ group: ChannelsLayout.Group, in layout: ChannelsLayout, _ channels: [SavedChannel]) -> ToolResult {
  groupShape.result(["groupID": .string(group.id), "name": .string(group.name),
                     "channels": members(of: group, in: layout, layout.ordered(channels.filter { !$0.trashed }))])
}

private func find(_ channelID: String, in channels: [SavedChannel]) throws -> SavedChannel {
  guard let channel = channels.first(where: { $0.id == channelID && !$0.trashed }) else {
    throw ToolFailure("No channel \(channelID). Give a channel's id, as `list_channel_groups` shows it.")
  }
  return channel
}

private func position(of groupID: String, in layout: ChannelsLayout) throws -> Int {
  guard let index = layout.groups.firstIndex(where: { $0.id == groupID }) else {
    throw ToolFailure("No channel group \(groupID). Give a group's id, as `list_channel_groups` shows it.")
  }
  return index
}

/// The `name` given, on one line.
private func groupName(_ arguments: Arguments) throws -> String {
  let name = try arguments.string("name").split(whereSeparator: \.isWhitespace).joined(separator: " ")
  guard (1...longestGroupName).contains(name.count) else {
    throw ToolFailure("Give the group a `name` of 1 to \(longestGroupName) characters.")
  }
  return name
}

/// Two groups of one name could not be told apart by what the person calls them.
private func checkUnused(_ name: String, by groupID: String?, in layout: ChannelsLayout) throws {
  if let other = layout.groups.first(where: { $0.id != groupID && $0.name.caseInsensitiveCompare(name) == .orderedSame }) {
    throw ToolFailure("There is already a channel group “\(other.name)” (\(other.id)).")
  }
}

/// The ids in a list that may be left out.
private func ids(_ value: JSONValue?) throws -> [String] {
  guard let value, value != .null else { return [] }
  let ids = value.array?.compactMap(\.string) ?? []
  guard let list = value.array, ids.count == list.count else { throw ToolFailure("Give `channelIDs` as a list of channel ids.") }
  return ids
}
