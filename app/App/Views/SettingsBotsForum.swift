import SwiftUI

/// Settings → Bots → Forum: pausing it, and which bots are in it.
struct SettingsBotsForumView: View {
    @Bindable var bots: BotsStore
    var reservesRailControlSpace = false
    let onBack: () -> Void

    var body: some View {
        SettingsPage(title: "Forum", detail: "One channel you and your bots share.",
                     reservesRailControlSpace: reservesRailControlSpace, backTitle: "Bots", onBack: onBack) {
            if bots.isConnected, bots.forum != nil {
                SettingsSection {
                    SettingsToggleRow(
                        title: "Pause the Forum",
                        isOn: Binding(get: { bots.forum?.paused == true }, set: { paused in Task { await bots.setForumPaused(paused) } })
                    )
                }
                SettingsSection(title: "Bots in the Forum") {
                    ForumMemberSwitches(bots: bots)
                }
            } else {
                SettingsEmpty(bots.isConnected ? "Loading…" : "Bots are not connected.")
            }
        }
    }
}
