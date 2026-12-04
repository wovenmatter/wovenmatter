import SwiftUI

struct SettingsAgentLogoSection<Style: AgentLogoStyle>: View {
    let style: Style.Type
    let settings: SettingsStore
    @State private var isSaving = false
    @State private var error: String?

    var body: some View {
        SettingsSection {
            SettingsRow(title: "Logo", detail: "Used throughout Woven Matter on all your machines.") {
                SettingsPicker("Logo", selection: Binding(
                    get: { settings.logoStyle(style) },
                    set: save
                ), options: Array(Style.allCases)) { $0.displayName }
                .disabled(isSaving || !settings.isCurrent)
            }
            if let error { SettingsError(error) }
        }
    }

    private func save(_ selection: Style) {
        isSaving = true
        error = nil
        Task {
            defer { isSaving = false }
            do {
                try await settings.setLogoStyle(selection)
            } catch {
                self.error = error.localizedDescription
            }
        }
    }
}
