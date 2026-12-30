import Foundation
import WovenProtocol

/// The profile editor offers the speeds any machine's sign-in has for a model, and saves the speed
/// it shows: only the person changes it.
@main
struct ChannelProfileSpeedTests {
    static func main() {
        func catalog(_ models: [(String, [String])]) -> ChannelModelCatalog {
            ChannelModelCatalog(providers: [ChannelProviderModels(id: "openai-codex", name: "ChatGPT", accessLabel: nil, models: models.map {
                ChannelModelOption(id: $0.0, name: $0.0, reasoning: true, contextWindow: 0, maxTokens: nil, input: [],
                                   pricing: nil, limit: nil, speeds: $0.1)
            })], reasoningLevels: [])
        }
        // This machine's plan has Ultrafast for Sol, the other's Fast.
        var both = catalog([("sol", ["standard", "ultrafast"]), ("luna", [])])
        both.add(catalog([("sol", ["standard", "fast"]), ("luna", []), ("astra", ["standard", "fast"])]), machine: "Other")
        let providers = both.providers
        precondition(ChannelModelCatalog.speeds(providers, "openai-codex/sol") == ["standard", "fast", "ultrafast"])
        precondition(ChannelModelCatalog.speeds(providers, "openai-codex/astra") == ["standard", "fast"])
        precondition(ChannelModelCatalog.speeds(providers, "openai-codex/luna").isEmpty)

        // Another main model keeps the speed, also one this list has no faster speed for, as after
        // another ChatGPT sign-in: Standard is saved only when the person picks it.
        var draft = ChannelProfileDraft()
        draft.speed = "fast"
        for model in ["sol", "astra", "luna"] {
            draft.main = "openai-codex/\(model)"
            precondition(draft.wire["main"]?.string == draft.main && draft.wire["speed"]?.string == "fast")
            precondition(ChannelModelCatalog.choices(providers, draft.main, chosen: draft.speed).contains("fast"))
        }
        draft.speed = "standard"
        precondition(draft.wire["speed"]?.string == "standard")

        // A saved speed no sign-in offers now shows as what it is, so Standard can be chosen instead.
        for (model, offered) in [("openai-codex/luna", []), ("openai-codex/astra", ["fast"])] {
            draft.main = model
            draft.speed = "ultrafast"
            precondition(ChannelModelCatalog.choices(providers, model, chosen: draft.speed) == ["standard"] + offered + ["ultrafast"])
            precondition(ChannelModelCatalog.speedName(providers, model, draft.speed) == "Ultrafast (not available)")
            draft.speed = "standard"
            precondition(ChannelModelCatalog.choices(providers, model, chosen: draft.speed) == (offered.isEmpty ? [] : ["standard"] + offered))
        }
        print("Channel profile speeds passed.")
    }
}
