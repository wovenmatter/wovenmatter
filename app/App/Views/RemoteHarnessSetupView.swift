import SwiftUI

/// Reuses the harness settings account controls and the reviewed remote
/// installer. Selecting a harness never initiates an authentication flow.
struct RemoteHarnessSetupView: View {
    @Bindable var application: ApplicationModel
    let machine: Machine
    let onClose: () -> Void
    @AppStorage private var savedSelection: String
    @AppStorage(WovenTheme.storageKey) private var themeRawValue = WovenTheme.green.rawValue
    @State private var selection = HarnessSetupSelection()
    @State private var step = 0
    @State private var expanded: Set<AgentRuntimeKind> = [.defaultAgent]
    @State private var showsPiSettings = false
    private var model: MachinesStore { application.machines }
    private var theme: WovenTheme { WovenTheme(rawValue: themeRawValue) ?? .green }
    private var busy: Bool { model.isBusy(machine.id) || installing }
    /// An install or check is running there. A person signing in doesn't hold it up.
    private var installing: Bool {
        model.isMaintainingHarnesses(on: machine.id) || model.isCheckingHarnesses(on: machine.id)
    }
    private var installingKind: AgentRuntimeKind? {
        selection.ordered.first { model.operation($0, on: machine.id) == .install }
    }

    /// The selected harnesses still to install there.
    private var installs: [AgentRuntimeKind] {
        selection.ordered.filter { kind in
            let harness = model.harness(kind, on: machine.id)
            return kind != .defaultAgent && HarnessSetupPresentation.offersInstall(
                installed: harness?.isInstalled == true, needsAdapter: harness?.needsAdapter == true, unavailable: harness?.state == .unavailable)
        }
    }

    init(application: ApplicationModel, machine: Machine, onClose: @escaping () -> Void) {
        self.application = application
        self.machine = machine
        self.onClose = onClose
        _savedSelection = AppStorage(wrappedValue: AgentRuntimeKind.defaultAgent.rawValue,
            "wovenmatter.remote-harness-selection.\(machine.id)")
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Set up harnesses").font(.system(size: 22, weight: .semibold))
                    Text(machine.name).font(.system(size: 13)).foregroundStyle(WovenPalette.mutedForeground)
                }
                Spacer()
                Button("Set up later", action: finish).buttonStyle(SettingsQuietButtonStyle())
            }.padding(24)
            if showsPiSettings {
                SettingsDefaultAgentView(model: application, initialScope: machine.id,
                    onBack: { showsPiSettings = false })
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        if step == 0 { choices } else { accounts }
                        if let error = model.serverErrors[machine.id] { SettingsError(error) }
                    }.padding(.horizontal, 24).padding(.bottom, 16)
                }.scrollIndicators(.never)
                HStack {
                    if step == 1 {
                        Button("Back") { step = 0 }
                            .buttonStyle(SettingsQuietButtonStyle()).disabled(busy)
                        Button("Retry selected installs", action: beginInstalls)
                            .buttonStyle(SettingsQuietButtonStyle()).disabled(busy || installs.isEmpty)
                    }
                    Spacer()
                    if step == 0 {
                        Button(installs.isEmpty ? "Continue" : "Install and continue") {
                            step = 1
                            expanded = selection.selected
                            beginInstalls()
                        }.buttonStyle(WovenPrimaryButtonStyle()).disabled(busy)
                    } else {
                        Button("Done", action: finish).buttonStyle(WovenPrimaryButtonStyle())
                    }
                }.padding(24)
            }
        }
        .frame(width: 760, height: 650)
        .foregroundStyle(WovenPalette.foreground)
        .background(theme.palette.workspace)
        .environment(\.wovenTheme, theme)
        .preferredColorScheme(theme.colorScheme)
        .disclosureGroupStyle(SettingsDisclosureGroupStyle())
        .task {
            selection.selected = Set(savedSelection.split(separator: ",").compactMap { AgentRuntimeKind(rawValue: String($0)) })
                .union([.defaultAgent])
            model.refreshHarnesses(on: machine.id)
        }
        .onChange(of: selection.selected) { _, _ in savedSelection = selection.ordered.map(\.rawValue).joined(separator: ",") }
    }

    private var choices: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Choose the harnesses to use on this device.").font(.system(size: 13))
            VStack(spacing: 0) {
                ForEach(AgentRuntimeKind.allCases.sorted { $0.presentationRank < $1.presentationRank }, id: \.self) { kind in
                    let harness = model.harness(kind, on: machine.id)
                    HStack(spacing: 12) {
                        HarnessLogoIcon(logo: HarnessLogo(runtimeKind: kind), size: 24)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(kind.displayName).font(.system(size: 13, weight: .medium))
                            Text(kind == .defaultAgent ? "Included" : harness?.state == .unavailable || harness?.needsAdapter == true ? harness?.state.displayName ?? ""
                                 : harness?.isInstalled == true ? "Installed" : "Install on this device")
                                .font(.system(size: 11.5)).foregroundStyle(WovenPalette.mutedForeground)
                        }
                        Spacer()
                        // A CLI without its adapter has nothing to install; its adapter comes with Woven Matter.
                        if harness?.needsAdapter != true {
                            Toggle(kind.displayName, isOn: Binding(get: { selection.selected.contains(kind) },
                                set: { selection.select(kind, enabled: $0) }))
                                .labelsHidden().toggleStyle(CompactSwitchToggleStyle()).disabled(kind == .defaultAgent || harness?.state == .unavailable)
                        }
                    }.padding(16)
                    if kind != AgentRuntimeKind.allCases.max(by: { $0.presentationRank < $1.presentationRank }) {
                        Rectangle().fill(theme.palette.border).frame(height: 1).padding(.horizontal, 16)
                    }
                }
            }.background(theme.palette.themeWhisper).clipShape(DesktopShapes.card)
            SettingsNote("Sign in after installation. You can skip any account and return later.")
        }
    }

    private var accounts: some View {
        VStack(alignment: .leading, spacing: 16) {
            if let installingKind { SettingsNote("Installing \(installingKind.displayName)…") }
            ForEach(selection.ordered, id: \.self) { kind in
                DisclosureGroup(isExpanded: Binding(get: { expanded.contains(kind) }, set: { if $0 { expanded.insert(kind) } else { expanded.remove(kind) } })) {
                    if kind == .defaultAgent {
                        Button("Open Pi Durable settings") { showsPiSettings = true }
                            .buttonStyle(SettingsQuietButtonStyle())
                    } else {
                        SettingsRemoteHarnessAccountView(model: model, runtimeKind: kind, machine: machine)
                        SettingsRemoteHarnessSoftware(model: model, runtimeKind: kind, machine: machine)
                    }
                } label: {
                    HStack(spacing: 10) {
                        HarnessLogoIcon(logo: HarnessLogo(runtimeKind: kind), size: 20)
                        Text(kind.displayName)
                    }
                }
            }
        }
    }

    /// The machine's server installs the selected harnesses in order.
    private func beginInstalls() {
        guard !installs.isEmpty else { return }
        model.installHarnesses(installs, on: machine.id)
    }

    private func finish() {
        onClose()
    }
}
