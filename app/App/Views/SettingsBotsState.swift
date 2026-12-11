import SwiftUI
import Observation

/// What a bots settings page is doing: its error, its running change, its question.
@MainActor @Observable
final class BotSettingsState {
    let bots: BotsStore
    var error: String?
    var confirmation: BotSettingsConfirmation?
    private(set) var pending = 0
    var disabled: Bool { !bots.isConnected || pending > 0 }

    init(bots: BotsStore) { self.bots = bots }

    /// Reads don't disable anything, so a background refresh never takes focus from a field.
    @discardableResult
    func load(_ work: @MainActor () async throws -> Void) async -> Bool {
        guard bots.isConnected else { return false }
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
        guard bots.isConnected else { error = "Bots are not connected."; return false }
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
        confirmation = BotSettingsConfirmation(title: title, action: action, destructive: destructive, work: work)
    }
}

struct BotSettingsConfirmation {
    let title: String
    let action: String
    let destructive: Bool
    let work: @MainActor () -> Void
}

struct BotSettingsConfirmationPresenter: ViewModifier {
    @Bindable var state: BotSettingsState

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

struct BotSettingsErrorNotice: View {
    @Bindable var state: BotSettingsState
    var body: some View {
        if let error = state.error {
            BotDismissibleError(text: error) { state.error = nil }
        }
    }
}
