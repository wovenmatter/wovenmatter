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

        // A saved speed no sign-in offers now shows as Standard and is kept while the model stays.
        draft.speed = "ultrafast"
        draft.setMain("openai-codex/luna", providers: providers)
        precondition(ChannelModelCatalog.speed(providers, draft.main, chosen: draft.speed) == "standard" && draft.speed == "ultrafast")
        print("Channel profile speeds passed.")
    }
}
