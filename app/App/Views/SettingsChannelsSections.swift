import SwiftUI
import Observation

/// Channel settings: profiles and channels.
/// Provider accounts, search and sign-ins are Woven's own, in Settings → Subscriptions & API Keys.
enum ChannelSettingsSection: String, CaseIterable, Identifiable, Sendable {
    case profiles, channels
    var id: String { rawValue }
    var title: String {
        switch self {
        case .profiles: "Profiles"
        case .channels: "Channels"
        }
    }
    var detail: String {
        switch self {
        case .profiles: "Main models, fallbacks, and model pools."
        case .channels: "Names, icons, profiles, memory, and deleted channels."
        }
    }
    var glyph: LucideGlyph {
        switch self {
        case .profiles: .brain
        case .channels: .bot
        }
    }
}

/// One settings section of the channels.
struct SettingsChannelsSectionPage: View {
    @Bindable var channels: ChannelsStore
    let section: ChannelSettingsSection
    var reservesRailControlSpace = false
    var backTitle = "Channels"
    let onBack: () -> Void
    @State private var state: ChannelSettingsState

    init(channels: ChannelsStore, section: ChannelSettingsSection, reservesRailControlSpace: Bool = false,
         backTitle: String = "Channels", onBack: @escaping () -> Void) {
        self.channels = channels; self.section = section
        self.reservesRailControlSpace = reservesRailControlSpace
        self.backTitle = backTitle
        self.onBack = onBack
        _state = State(initialValue: ChannelSettingsState(channels: channels))
    }

    var body: some View {
        SettingsPage(title: section.title, detail: section.detail,
                     reservesRailControlSpace: reservesRailControlSpace, backTitle: backTitle, onBack: onBack) {
            ChannelSettingsErrorNotice(state: state)
            if !channels.isConnected { SettingsEmpty("Channels are not connected.") }
            sectionBody
                .disabled(state.disabled)
        }
        .font(.settingsText)
        .buttonStyle(SettingsQuietButtonStyle())
        .modifier(ChannelSettingsConfirmationPresenter(state: state))
    }

    @ViewBuilder private var sectionBody: some View {
        switch section {
        case .profiles: ChannelSettingsProfiles(state: state)
        case .channels: ChannelSettingsList(state: state)
        }
    }
}

@MainActor @Observable
final class ChannelSettingsState {
    let channels: ChannelsStore
    var error: String?
    var confirmation: ChannelSettingsConfirmation?
    private(set) var pending = 0
    var disabled: Bool { !channels.isConnected || pending > 0 }

    init(channels: ChannelsStore) { self.channels = channels }

    /// Reads don't disable anything, so a background refresh never takes focus from a field.
    @discardableResult
    func load(_ work: @MainActor () async throws -> Void) async -> Bool {
        guard channels.isConnected else { return false }
        do {
            try await work()
            return true
        } catch is CancellationError {
            return false
        } catch {
            self.error = error.localizedDescription
            return false
        }
    }

    /// A change: the section's controls wait until it finishes.
    @discardableResult
    func run(_ work: @MainActor () async throws -> Void) async -> Bool {
        guard channels.isConnected else { error = "Channels are not connected."; return false }
        error = nil
        pending += 1
        defer { pending -= 1 }
        do {
            try await work()
            return true
        } catch is CancellationError {
            return false
        } catch {
            self.error = error.localizedDescription
            return false
        }
    }

    func confirm(_ title: String, action: String, destructive: Bool = true,
                 work: @escaping @MainActor () -> Void) {
        confirmation = ChannelSettingsConfirmation(title: title, action: action, destructive: destructive, work: work)
    }
}

struct ChannelSettingsConfirmation {
    let title: String
    let action: String
    let destructive: Bool
    let work: @MainActor () -> Void
}

struct ChannelSettingsConfirmationPresenter: ViewModifier {
    @Bindable var state: ChannelSettingsState

    func body(content: Content) -> some View {
        content.confirmationDialog(state.confirmation?.title ?? "", isPresented: Binding(
            get: { state.confirmation != nil }, set: { if !$0 { state.confirmation = nil } }
        ), titleVisibility: .visible, presenting: state.confirmation) { item in
            Button(item.action, role: item.destructive ? .destructive : nil) {
                state.confirmation = nil
                item.work()
            }
            .disabled(state.disabled)
            Button("Cancel", role: .cancel) { state.confirmation = nil }
        }
    }
}

struct ChannelSettingsErrorNotice: View {
    @Bindable var state: ChannelSettingsState
    var body: some View {
        if let error = state.error {
            ChannelDismissibleError(text: error) { state.error = nil }
        }
    }
}
