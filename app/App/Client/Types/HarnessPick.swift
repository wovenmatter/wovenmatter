import Foundation
import WovenProtocol

/// Another harness picked in a chat's model menu. Nothing changes until the
/// chat's next message, which switches the chat to it with what was picked
/// for it (`SendTurn.runtime`); the owner works out the rest. It is kept in
/// this window only, and goes once the chat runs on it.
struct HarnessPick: Equatable {
    var runtime: RuntimeKind
    /// The model, thinking level and permission mode picked for it.
    var chosen = SessionSettingsChange()
    /// What the owner said the switch would run with (`SwitchChoices`).
    var answer: Answer?

    struct Answer: Equatable {
        /// What was picked when the owner was asked.
        let chosen: SessionSettingsChange
        let choices: RuntimeChoices
    }

    /// What asking the owner depends on.
    var question: [String?] { [runtime.rawValue, chosen.model, chosen.thinking, chosen.permission] }

    /// What the composer shows: the owner's answer, and until it answers
    /// again, a choice picked since in its place (a model without the level
    /// that went with the one before).
    var choices: RuntimeChoices? {
        guard var choices = answer?.choices else { return nil }
        guard answer?.chosen != chosen else { return choices }
        if let model = chosen.model, model != choices.model {
            choices.model = model
            choices.thinking = nil
        }
        choices.thinking = chosen.thinking ?? choices.thinking
        choices.permission = chosen.permission ?? choices.permission
        return choices
    }
}

extension SessionStore {
    /// What the composer shows while a harness is picked, with the options
    /// it offers on `machineID`; nil until the owner has said.
    func pickedSettings(machineID: String, in settings: SettingsStore) -> SessionSettings? {
        guard let pick = harnessPick, let choices = pick.choices else { return nil }
        return settings.sessionSettings(runtime: pick.runtime, machineID: machineID, choices: choices)
    }

    /// Picks `runtime` for the next message, or takes the pick back when it
    /// is the chat's own harness.
    func pick(_ runtime: RuntimeKind) {
        guard runtime != harnessPick?.runtime else { return }
        harnessPick = runtime == currentRuntime ? nil : HarnessPick(runtime: runtime)
    }

    /// Adds a choice to the pick.
    func pick(_ change: SessionSettingsChange) {
        harnessPick?.chosen.merge(change)
    }
}

extension SessionSettings {
    /// Its model and thinking level on `runtime`, by the names the menus show.
    func stamp(_ runtime: RuntimeKind) -> RuntimeStamp {
        RuntimeStamp(runtime: runtime, model: model,
                     modelName: model.map { SessionOptionMetadata.modelButtonLabel(id: $0, metadata: modelOptionMetadata[$0]) },
                     thinking: thinking, thinkingName: thinking.map { thinkingOptionMetadata[$0]?.name ?? $0 })
    }
}
