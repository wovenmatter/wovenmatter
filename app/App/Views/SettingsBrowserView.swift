import SwiftUI
import WovenProtocol

struct SettingsBrowserView: View {
    let settings: SettingsStore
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
            SettingsSection(title: "Sign-ins") {
                SettingsToggleRow(title: "Sync sign-ins across your Macs", isOn: Binding(
                    get: { BrowserSignIns.enabled(settings.values[BrowserSignIns.settingKey]) },
                    set: { on in Task { try? await settings.set(BrowserSignIns.settingKey, to: .bool(on)) } }))
            }
        }
        .onChange(of: darkMode) { _, dark in
            WMBrowserRuntime.shared().darkMode = dark
        }
    }
}
