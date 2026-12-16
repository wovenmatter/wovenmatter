import SwiftUI

/// A device the Inbox's filter can choose: this one, or a Mac or Linux machine.
struct InboxDevice: Identifiable, Equatable {
    let id: String
    let name: String
}

/// The Inbox's one filter control, beside the search field: a button that
/// opens a menu of check rows, as the Mac's popover has them. What to show
/// comes first; then Device and Project for chats, and Channel and Group for
/// channels, each a titled section. Group hides while there are none. The rows
/// stay in one menu: nested submenus of a menu button showed every row disabled
/// on iOS 26.
struct InboxFilterMenu: View {
    @Binding var filter: InboxFilter
    let devices: [InboxDevice]
    /// Every project, in the sidebar's order.
    let projects: [ProjectRecord]
    /// The channels, or nil while there are none.
    let channels: [ChannelSummary]?
    let groups: [ChannelGroup]
    @Environment(\.wovenTheme) private var theme

    var body: some View {
        Menu {
            section("Show") {
                check("Chats and channels", chosen: filter.show == .all) { filter.show = .all }
                check("Chats", chosen: filter.show == .chats) { filter.chooseChats { $0.show = .chats } }
                check("Channels", chosen: filter.show == .channels) { filter.chooseChannels { $0.show = .channels } }
            }
            if filter.show != .channels { chatChoices }
            if filter.show != .chats, let channels { channelChoices(channels) }
            if filter.isFiltering {
                Divider()
                Button("Clear filters") { filter.clear() }
                    .accessibilityIdentifier("inbox-filter-clear")
            }
        } label: {
            LucideIcon(glyph: .listFilter, size: 18)
                .foregroundStyle(filter.isFiltering ? WovenPalette.foreground : WovenPalette.mutedForeground)
                .frame(width: 44, height: 44)
                .background(filter.isFiltering ? theme.palette.themeSoft : theme.palette.themeWhisper,
                            in: RoundedRectangle(cornerRadius: WovenMetrics.controlRadius, style: .continuous))
                .contentShape(Rectangle())
        }
        .accessibilityLabel("Filter")
        .accessibilityValue(filter.isFiltering ? "On" : "Off")
        .accessibilityHint("Chooses chats or channels, a device, project, channel or group")
        .accessibilityIdentifier("inbox-filter")
    }

    // MARK: Chats

    @ViewBuilder private var chatChoices: some View {
        section("Device") {
            check("All devices", chosen: filter.machineID == nil) { filter.chooseChats { $0.machineID = nil } }
            ForEach(devices) { device in
                check(device.name, chosen: filter.machineID == device.id) {
                    filter.chooseChats {
                        $0.machineID = device.id
                        // A project not on that device would hide everything.
                        if projects.first(where: { $0.id == filter.projectID })?.machineIDs.contains(device.id) != true {
                            $0.projectID = nil
                        }
                    }
                }
            }
        }
        let projects = projects.filter { project in filter.machineID.map(project.machineIDs.contains) ?? true }
        if !projects.isEmpty {
            section("Project") {
                check("All projects", chosen: filter.projectID == nil) { filter.chooseChats { $0.projectID = nil } }
                ForEach(projects) { project in
                    check(project.name, chosen: filter.projectID == project.id) { filter.chooseChats { $0.projectID = project.id } }
                }
            }
        }
    }

    // MARK: Channels

    @ViewBuilder private func channelChoices(_ channels: [ChannelSummary]) -> some View {
        section("Channel") {
            check("All channels", chosen: filter.channelID == nil) { filter.chooseChannels { $0.channelID = nil } }
            ForEach(channels) { channel in
                check(channel.name, chosen: filter.channelID == channel.id) { filter.chooseChannels { $0.channelID = channel.id } }
            }
        }
        if !groups.isEmpty {
            section("Group") {
                check("All groups", chosen: filter.groupID == nil) { filter.chooseChannels { $0.groupID = nil } }
                ForEach(groups.sorted { ($0.position, $0.id) < ($1.position, $1.id) }) { group in
                    check(group.name, chosen: filter.groupID == group.id) { filter.chooseChannels { $0.groupID = group.id } }
                }
            }
        }
    }

    // MARK: Parts

    private func section<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        Section(title) { content() }
    }

    /// A check row, as Move to Project draws its choices.
    private func check(_ title: String, chosen: Bool, choose: @escaping () -> Void) -> some View {
        Button(action: choose) {
            if chosen { Label(title, glyph: .check) } else { Text(title) }
        }
        .accessibilityAddTraits(chosen ? .isSelected : [])
    }
}
