import Foundation
import WovenProtocol

/// The profile editor offers the speeds any machine's sign-in has for a model, and changing the
/// main model keeps a speed only where the new one offers it.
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

        var draft = ChannelProfileDraft()
        draft.setMain("openai-codex/sol", providers: providers)
        draft.speed = "fast"
        draft.setMain("openai-codex/astra", providers: providers)
        precondition(draft.speed == "fast")
        draft.setMain("openai-codex/luna", providers: providers)
        precondition(draft.speed == "standard")

        // A saved speed no sign-in offers now is kept while the model stays, and shows as what it
        // is, so Standard can be chosen instead.
        for (model, offered) in [("openai-codex/luna", []), ("openai-codex/astra", ["fast"])] {
            draft.setMain(model, providers: providers)
            draft.speed = "ultrafast"
            draft.setMain(model, providers: providers)
            precondition(draft.speed == "ultrafast")
            precondition(ChannelModelCatalog.choices(providers, model, chosen: draft.speed) == ["standard"] + offered + ["ultrafast"])
            precondition(ChannelModelCatalog.speedName(providers, model, draft.speed) == "Ultrafast (not available)")
            draft.speed = "standard"
            precondition(ChannelModelCatalog.choices(providers, model, chosen: draft.speed) == (offered.isEmpty ? [] : ["standard"] + offered))
        }
        print("Channel profile speeds passed.")
    }
}
