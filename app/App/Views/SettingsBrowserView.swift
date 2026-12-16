import SwiftUI
import WovenProtocol

struct SettingsBrowserView: View {
    @Bindable var model: ApplicationModel
    private var settings: SettingsStore { model.settings }
    @State private var saving = false
    @State private var failure: String?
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
                SettingsToggleRow(title: "Sync browser sign-ins", isOn: Binding(
                    get: { BrowserSignIns.enabled(settings.values[BrowserSignIns.settingKey]) },
                    set: { on in Task { try? await settings.set(BrowserSignIns.settingKey, to: .bool(on)) } }))
            }
            SettingsSection(title: "Background browsers", detail: "Let agents browse on these machines without an open Mac window. When sign-in sync is on, these machines receive encrypted copies of your site cookies.") {
                ForEach(model.machines.machines) { machine in
                    let enabled = settings.values[BackgroundAccess.key(machine: machine.id)]?.bool == true
                    SettingsToggleRow(title: machine.name, detail: machine.platform.displayName,
                                      isOn: grant(machine.id))
                    ForEach(model.channels.channels.filter { $0.machineID == machine.id }
                        .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }) { channel in
                        SettingsToggleRow(title: channel.name, detail: "Channel on " + machine.name,
                                          isOn: grant(machine.id, channel: channel.id))
                            .padding(.leading, 20).disabled(!enabled)
                    }
                }
                SettingsNote("Only enable machines you trust. Agents and programs running as the Linux user can read its keys and access all shared sign-ins. Channels also need their own permission. Offline machines receive changes when they reconnect.")
                if let failure { SettingsNote(failure) }
            }
            .disabled(saving || !settings.isCurrent)
        }
        .onChange(of: darkMode) { _, dark in
            WMBrowserRuntime.shared().darkMode = dark
        }
    }

    private func grant(_ machine: String, channel: String? = nil) -> Binding<Bool> {
        Binding(get: {
            settings.values[BackgroundAccess.key(machine: machine, channel: channel)]?.bool == true
        }, set: { enabled in
            guard !saving, let server = model.server, let local = model.thisMachineID,
                  let key = ServerEntry.browserWindowKey(machine: local) else {
                failure = "Browser settings are unavailable. Reconnect to this Mac and try again."
                return
            }
            saving = true
            failure = nil
            Task {
                defer { saving = false }
                do {
                    _ = try await server.call(SetBackgroundAccess(key: key.base64EncodedString(), machine: machine,
                                                                  channel: channel, enabled: enabled))
                    await settings.reload()
                } catch { failure = error.localizedDescription }
            }
        })
    }
}
