import SwiftUI
import WovenProtocol

/// Settings → Bots, top to bottom: where the bots run, what is set for every bot, and the
/// bots themselves. Everything with more to it opens its own page.
struct SettingsBotsView: View {
    @Bindable var model: ApplicationModel
    var reservesRailControlSpace = false
    var backTitle = "Settings"
    let onBack: () -> Void
    var onOpenUpdates: () -> Void = {}
    var onOpenResources: () -> Void = {}
    var onOpenModels: () -> Void = {}
    var onOpenWovenMCP: () -> Void = {}
    var onOpenForum: () -> Void = {}
    var onOpenBot: (String) -> Void = { _ in }
    var onOpenDeletedBots: () -> Void = {}

    private var bots: BotsStore { model.bots }
    @State private var profiles: [PiBotProfile] = []
    @State private var deletedCount = 0

    var body: some View {
        SettingsPage(
            title: "Bots",
            reservesRailControlSpace: reservesRailControlSpace,
            backTitle: backTitle,
            onBack: onBack
        ) {
            UpdatesStatusLink(updates: model.updates, onOpen: onOpenUpdates)
            SettingsBotsWhereSection(model: model, onOpenResources: onOpenResources)
            if bots.hostMachine != nil { everyBotSection }
            if bots.isConnected { botsSection }
        }
        .task(id: "\(bots.isConnected):\(bots.settingsRevision)") {
            guard bots.isConnected else { return }
            // Only what the rows say: a failure shows on the page each one opens.
            async let profiles = try? bots.profiles()
            async let deleted = try? bots.deletedBots()
            self.profiles = await profiles ?? []
            deletedCount = await deleted?.count ?? 0
        }
    }

    // MARK: Every bot

    private var everyBotSection: some View {
        SettingsSection(title: "For every bot") {
            if bots.isConnected {
                SettingsDestinationRow(
                    title: "Models",
                    value: needsModel || profiles.isEmpty ? nil : profiles.count == 1 ? "1 profile" : "\(profiles.count) profiles",
                    status: needsModel ? "Choose a model" : nil,
                    statusTone: .warning,
                    icon: { LucideIcon(glyph: .brain, size: 15) },
                    action: onOpenModels
                )
            }
            SettingsDestinationRow(
                title: "Woven MCP",
                status: bots.toolsPaused ? "Off" : "On",
                statusTone: bots.toolsPaused ? .neutral : .good,
                icon: { LucideIcon(glyph: .plug, size: 15) },
                action: onOpenWovenMCP
            )
            if bots.isConnected {
                if let forum = bots.forum {
                    SettingsDestinationRow(
                        title: "Forum",
                        value: forum.paused ? nil : "\(forum.activeBotIDs.count) of \(forum.bots.count) bots",
                        status: forum.paused ? "Paused" : nil,
                        statusTone: .warning,
                        icon: { LucideIcon(glyph: .messageSquare, size: 15) },
                        action: onOpenForum
                    )
                }
                BotSettingsIconRow(title: "Your name", glyph: .userRound) {
                    BotSettingsNameField(label: "Your name", value: bots.userName, allowsEmpty: true) { await bots.setUserName($0) }
                }
            }
        }
    }

    private var needsModel: Bool { bots.onboarding.map { !$0.mainModelAvailable } ?? false }

    // MARK: The bots

    private var botsSection: some View {
        SettingsSection(title: "Your bots") {
            ForEach(bots.layout.rows) { row in
                SettingsDestinationRow(
                    title: row.bot.name,
                    value: row.bot.defaultProfile ? nil : row.bot.profileName,
                    status: status(row.bot),
                    statusTone: .warning,
                    icon: { LucideIcon(glyph: .bot, size: 15) },
                    action: { onOpenBot(row.bot.id) }
                )
                .padding(.leading, row.isTeamMember ? 28 : 0)
            }
            if deletedCount > 0 {
                Button("Deleted bots (\(deletedCount))", action: onOpenDeletedBots)
                    .buttonStyle(SettingsQuietButtonStyle())
                    .padding(.top, 12)
            }
        }
    }

    private func status(_ bot: PiBotSummary) -> String? {
        switch bot.modelStatus?.kind {
        case .paused: "Out of usage"
        case .fallback: "Fallback"
        case .returned, nil: nil
        }
    }
}
