import SwiftUI

/// The Settings tab. Each row opens its page on this tab's stack.
struct SettingsList: View {
    @Bindable var model: MobileModel

    private var app: ApplicationModel { model.app }
    private var machines: MachinesStore { app.machines }

    var body: some View {
        List {
            Section {
                SettingsLinkRow(title: "General", glyph: .settings,
                                detail: "Version, appearance, and name.", page: .general)
                    .accessibilityIdentifier("settings-general")
                if model.deviceID != nil {
                    SettingsLinkRow(title: "Subscriptions & API Keys", glyph: .keyRound,
                                    detail: "Model providers and web search.",
                                    page: .providers)
                        .accessibilityIdentifier("settings-providers")
                    SettingsLinkRow(title: "Quick Chat", glyph: .messageSquare,
                                    detail: "Models and defaults.",
                                    value: quickChatStatus.text, tone: quickChatStatus.tone, page: .quickChat)
                        .accessibilityIdentifier("settings-quick-chat")
                }
                SettingsLinkRow(title: "Devices", glyph: .container,
                                detail: "Where your chats run.",
                                value: devicesStatus.text, tone: devicesStatus.tone, page: .devices)
                    .accessibilityIdentifier("settings-devices")
                SettingsLinkRow(title: "Dictation", glyph: .mic,
                                detail: "Language and history.", page: .dictation)
                    .accessibilityIdentifier("settings-dictation")
            }
            Section {
                Link("Privacy Policy", destination: URL(string: "https://wovenmatter.com/privacy")!)
                    .frame(minHeight: 44)
                    .settingsRow()
                    .accessibilityIdentifier("settings-privacy")
                Link("Support", destination: URL(string: "https://wovenmatter.com/info")!)
                    .frame(minHeight: 44)
                    .settingsRow()
                    .accessibilityIdentifier("settings-support")
            }
        }
        .listSectionSpacing(.compact)
        .contentMargins(.top, 4, for: .scrollContent)
        .mobilePageTitle("Settings", root: true) { EmptyView() }
        .settingsScope(model, active: model.tab == .settings)
    }

    private var devicesStatus: (text: String, tone: SettingsTone?) {
        guard machines.isConnected else { return ("Not connected", nil) }
        if machines.cannotSync { return ("Can’t sync", .warning) }
        let connected = machines.connectedMachines
        return (connected.count == 1 ? "1 device" : "\(connected.count) devices", connected.contains(where: \.isOnline) ? .good : nil)
    }

    private var quickChatStatus: (text: String, tone: SettingsTone) {
        let ready = model.deviceID.map { !app.connections.connections(on: $0).availableModelProviderIDs.isEmpty } ?? false
        return ready ? ("Ready", .good) : ("Not set up", .warning)
    }
}

/// The page each Settings row opens.
struct SettingsPageView: View {
    @Bindable var model: MobileModel
    let page: SettingsPage

    var body: some View {
        let deviceID = model.deviceID ?? ""
        Group {
            switch page {
            case .general: GeneralPage(model: model, deviceID: deviceID)
            case .devices: DevicesPage(model: model, connector: model.connector)
            case .connect: ConnectPage(model: model, connector: model.connector)
            case .quickChat: QuickChatPage(model: model, deviceID: deviceID)
            case .providers: ProvidersPage(model: model, deviceID: deviceID)
            case .provider(let id):
                if let row = ProviderRow.row(id) { ProviderPage(model: model, deviceID: deviceID, row: row) }
            case .modelServer(let id): ModelServerPage(model: model, deviceID: deviceID, serverID: id)
            case .defaultModel: DefaultModelPage(model: model, deviceID: deviceID)
            case .composerModels: ComposerModelsPage(model: model)
            case .dictation: DictationPage(model: model)
            }
        }
        .settingsScope(model)
    }
}

private extension View {
    /// Quick Chat's settings are this device's own.
    func settingsScope(_ model: MobileModel, active: Bool = true) -> some View {
        // The tab root stays mounted even when another tab is visible.
        task(id: active ? model.deviceID : nil) {
            guard active, let deviceID = model.deviceID else { return }
            let connections = model.app.connections
            if connections.scope != deviceID { connections.changeScope(deviceID) }
            connections.loadAccounts(on: deviceID)
        }
    }
}
