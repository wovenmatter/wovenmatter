import SwiftUI

struct SettingsBrowserView: View {
    var reservesRailControlSpace = false
    var onBack: () -> Void

    @AppStorage(WebLinkDestination.storageKey) private var webLinkDestination = WebLinkDestination.defaultChoice
    @AppStorage(WorkspaceAssetSession.darkModeKey) private var darkMode = false

    var body: some View {
        SettingsPage(
            title: "Browser",
            reservesRailControlSpace: reservesRailControlSpace,
            onBack: onBack
        ) {
            SettingsSection(title: "Open Links", detail: "Choose where you want to open links by default.") {
                EmptyView()
            } accessory: {
                SettingsPicker("Open Links", selection: $webLinkDestination, options: WebLinkDestination.allCases) { $0.title }
            }
            SettingsSection(title: "Appearance") {
                SettingsToggleRow(title: "Dark mode", isOn: $darkMode)
            }
        }
        .onChange(of: darkMode) { _, dark in
            WMBrowserRuntime.shared().darkMode = dark
        }
    }
}
