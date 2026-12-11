import SwiftUI

/// A device the Inbox's filter can choose: this one, or a Mac or Linux machine.
struct InboxDevice: Identifiable, Equatable {
    let id: String
    let name: String
}

/// The Inbox's one filter control, beside the search field: a button that
/// opens a menu of check rows, as the Mac's popover has them. What to show
/// comes first; then Device and Project for chats, and Bot (the Forum among
/// them), Group and Team for bots, each a titled section. Group and Team hide
/// while there are none. The rows stay in one menu: nested submenus of a menu
/// button showed every row disabled on iOS 26.
struct InboxFilterMenu: View {
    @Binding var filter: InboxFilter
    let devices: [InboxDevice]
    /// Every project, in the sidebar's order.
    let projects: [ProjectRecord]
    /// The bots, or nil while no machine runs them.
    let bots: [PiBotSummary]?
    let groups: [PiBotGroup]
    @Environment(\.wovenTheme) private var theme

    var body: some View {
        Menu {
            section("Show") {
                check("Chats and bots", chosen: filter.show == .all) { filter.show = .all }
                check("Chats", chosen: filter.show == .chats) { filter.chooseChats { $0.show = .chats } }
                check("Bots", chosen: filter.show == .bots) { filter.chooseBots { $0.show = .bots } }
            }
            if filter.show != .bots { chatChoices }
            if filter.show != .chats, let bots { botChoices(bots) }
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
        .accessibilityHint("Chooses chats or bots, a device, project, bot, group or team")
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

    // MARK: Bots

    @ViewBuilder private func botChoices(_ bots: [PiBotSummary]) -> some View {
        section("Bot") {
            check("All bots", chosen: filter.botID == nil) { filter.chooseBots { $0.botID = nil } }
            check("Forum", chosen: filter.botID == BotTarget.forumBotID) { filter.chooseBots { $0.botID = BotTarget.forumBotID } }
            ForEach(bots) { bot in
                check(bot.name, chosen: filter.botID == bot.id) { filter.chooseBots { $0.botID = bot.id } }
            }
        }
        if !groups.isEmpty {
            section("Group") {
                check("All groups", chosen: filter.groupID == nil) { filter.chooseBots { $0.groupID = nil } }
                ForEach(groups.sorted { ($0.position, $0.id) < ($1.position, $1.id) }) { group in
                    check(group.name, chosen: filter.groupID == group.id) { filter.chooseBots { $0.groupID = group.id } }
                }
            }
        }
        let teams = Self.teams(bots)
        if !teams.isEmpty {
            section("Team") {
                check("All teams", chosen: filter.teamID == nil) { filter.chooseBots { $0.teamID = nil } }
                ForEach(teams) { manager in
                    check(manager.name, chosen: filter.teamID == manager.id) { filter.chooseBots { $0.teamID = manager.id } }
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

    /// Managers with a team, named by the manager.
    static func teams(_ bots: [PiBotSummary]) -> [PiBotSummary] {
        let managers = Set(bots.compactMap(\.managerId))
        return bots.filter { managers.contains($0.id) }
    }
}
