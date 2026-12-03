import SwiftUI
import WovenProtocol

/// Add Cloud Workspace: a Linux workspace Woven Matter runs on boat, chosen by
/// plan. It joins like any remote workspace: its agents, files and bots, and a
/// direct connection from this UI. For now it is made with the person's own
/// boat API key; Woven Matter's own billing and accounts come later.
struct SettingsCloudWorkspace: View {
    @Bindable var model: MachinesStore
    @State private var plan = CloudPlan.all[0]
    @State private var name = ""
    @State private var apiKey = ""
    @State private var replacingKey = false
    @State private var acknowledged = false

    private var needsKey: Bool { model.hasBoatAPIKey != true || replacingKey }
    private var trimmedKey: String { apiKey.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var creating: Bool { model.isCreatingCloudWorkspace }

    var body: some View {
        Group {
            planSection
            boatSection
            createSection
        }
        .task { await model.loadCloudAccount() }
    }

    private var planSection: some View {
        SettingsSection(title: "Plan", detail: "A Linux workspace with persistent files that stays on, sized by plan.") {
            SettingsRow(title: "Size", detail: "Charged monthly. Change plans by creating another workspace.") {
                SettingsPicker("Plan", selection: $plan, options: CloudPlan.all, popoverWidth: 280) { option in
                    "\(option.name) · $\(option.monthlyPriceUSD)/month"
                }
            }
            SettingsInset {
                VStack(alignment: .leading, spacing: 8) {
                    SettingsValueRow(label: "Processor", value: "\(plan.vcpus) vCPUs")
                    SettingsValueRow(label: "Memory", value: "\(plan.memoryGB) GB")
                    SettingsValueRow(label: "Storage", value: "\(plan.diskGB) GB")
                    SettingsValueRow(label: "Bots running at once", value: "About \(plan.botsAtOnce)")
                }
            }
            SettingsNote("Sign in to Codex, Claude Code, Pi Durable, OpenCode and Grok Build there as on any remote workspace. "
                         + "Any number of bots can live there; the plan sets how many run at the same moment.")
        }
        .disabled(creating)
    }

    @ViewBuilder private var boatSection: some View {
        SettingsSection(title: "boat account", detail: "While cloud hosting is in testing, workspaces run on your own boat account.") {
            if needsKey {
                SettingsField("boat API key") {
                    SecureField("Paste the key from boat's dashboard", text: $apiKey)
                        .wovenInput()
                }
                if replacingKey {
                    HStack(spacing: 8) {
                        Button("Save") {
                            Task {
                                await model.setBoatAPIKey(trimmedKey)
                                // Kept for another try when saving failed.
                                guard model.cloudError == nil else { return }
                                apiKey = ""
                                replacingKey = false
                            }
                        }
                        .disabled(trimmedKey.isEmpty)
                        Button("Cancel") {
                            apiKey = ""
                            replacingKey = false
                        }
                    }
                    .buttonStyle(SettingsQuietButtonStyle())
                }
                SettingsNote("Kept in this Mac's Keychain only. It never syncs, so no other machine, the cloud workspace included, can use your boat account. "
                             + "This Mac uses it to update, start and remove its cloud workspaces.")
            } else {
                SettingsRow(title: "API key", detail: "Kept in this Mac's Keychain only.") {
                    SettingsStatus("Saved", tone: .good)
                    Menu("Manage") {
                        Button("Replace…") { replacingKey = true }
                        Button("Remove", role: .destructive) { Task { await model.setBoatAPIKey(nil) } }
                    }
                    .menuStyle(.button)
                    .fixedSize()
                    .buttonStyle(SettingsQuietButtonStyle())
                }
            }
        }
        .disabled(creating)
    }

    private var createSection: some View {
        SettingsSection(title: "Create cloud workspace") {
            SettingsField("Name") {
                TextField("Cloud \(plan.name)", text: $name)
                    .wovenInput()
            }
            SettingsNote("boat runs this machine and can see what runs on it. Your API keys and sign-ins reach it as they reach your other machines, "
                         + "and its agents and bots can reach this Mac as your other workspaces can.")
            Toggle("I understand boat hosts this workspace", isOn: $acknowledged)
                .disabled(creating)
            Button(creating ? "Creating…" : "Create cloud workspace") {
                let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
                model.createCloudWorkspace(plan: plan, name: trimmedName.isEmpty ? nil : trimmedName,
                                           boatAPIKey: needsKey ? trimmedKey : nil)
                apiKey = ""
                replacingKey = false
            }
            .buttonStyle(WovenPrimaryButtonStyle())
            .disabled(creating || !acknowledged || (needsKey && trimmedKey.isEmpty))
            if creating { WorkspaceInstallProgress(stage: model.cloudStage, target: "the workspace", cloud: true) }
            if let error = model.cloudError { SettingsError(error) }
        }
    }
}
