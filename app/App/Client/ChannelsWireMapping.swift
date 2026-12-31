import Foundation
import WovenProtocol

// What the channels views show, from the runtime's shapes (`ChannelsWire`) and from
// what the library holds while a channel's machine is away.

enum ChannelsDate {
    /// The runtime writes ISO 8601 times, with or without fractional seconds.
    static func parse(_ text: String) -> Date {
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return fractional.date(from: text) ?? ISO8601DateFormatter().date(from: text) ?? .distantPast
    }
}

extension ChannelSummary {
    init(_ channel: ChannelsWire.ChannelSummary, machineID: String) {
        self.init(id: channel.id, name: channel.name, machineID: machineID, createdAt: ChannelsDate.parse(channel.createdAt), groupId: nil,
                  moving: channel.moving == true, profileId: channel.profileId, profileName: channel.profileName,
                  defaultProfile: channel.defaultProfile, modelStatus: channel.modelStatus.map(ModelStatus.init))
    }

    /// A channel as the library holds it: no profile or model status.
    init(saved channel: SavedChannel) {
        self.init(id: channel.id, name: channel.name, machineID: channel.hostMachineID, createdAt: channel.createdAt, groupId: nil,
                  profileId: nil, profileName: nil, defaultProfile: false, modelStatus: nil)
    }
}

extension ChannelSummary.ModelStatus {
    init(_ status: ChannelsWire.ModelStatusSummary) {
        let kind: Kind = switch status.kind {
        case "paused": .paused
        case "returned": .returned
        default: .fallback
        }
        self.init(kind: kind, at: status.at, primary: status.primary, active: status.active, limits: status.limits.map { limit in
            let kind: Limit.Kind = switch limit.kind {
            case "five_hour": .fiveHour
            case "weekly": .weekly
            case "credits": .credits
            default: .other
            }
            return Limit(model: limit.model, account: limit.account, kind: kind, resetsAt: limit.resetsAt, retryAt: limit.retryAt)
        })
    }
}

extension ChannelThread {
    init(_ thread: ChannelsWire.ThreadSummary) {
        self.init(conversationId: thread.conversationId, parentConversationId: thread.parentConversationId,
                  forkedAt: thread.forkedAt, title: thread.title, createdAt: ChannelsDate.parse(thread.createdAt),
                  isPinned: thread.pinned == true)
    }

    /// `record` is its session as the chat lists have it, which a new title or pin reaches first.
    init(saved chat: SavedChannelChat, record: WorkspaceConversationRecord? = nil) {
        self.init(conversationId: chat.conversationID, parentConversationId: chat.parentConversationID, forkedAt: nil,
                  title: record?.title ?? chat.session.title, createdAt: chat.session.createdAt,
                  isPinned: record?.isPinned ?? chat.session.pinned)
    }
}

// MARK: - Models and profiles

extension ChannelModelCatalog {
    init(_ catalog: ChannelsWire.ModelCatalog) {
        func rates(_ rates: ChannelsWire.PriceRates) -> ChannelPriceRates {
            ChannelPriceRates(input: rates.input, output: rates.output, cacheRead: rates.cacheRead, cacheWrite: rates.cacheWrite)
        }
        self.init(providers: catalog.providers.map { provider in
            ChannelProviderModels(id: provider.id, name: provider.name,
                                accessLabel: provider.access.kind == "unknown" ? nil : provider.access.label,
                                models: provider.models.map { model in
                let status: ChannelModelPricing.Status = switch model.pricing.status {
                case "listed": .listed
                case "zero": .zero
                default: .unknown
                }
                let pricing = ChannelModelPricing(status: status, rates: model.pricing.rates.map(rates), tiers: (model.pricing.tiers ?? []).map {
                    .init(rates: ChannelPriceRates(input: $0.input, output: $0.output, cacheRead: $0.cacheRead, cacheWrite: $0.cacheWrite),
                          inputTokensAbove: $0.inputTokensAbove)
                })
                return ChannelModelOption(id: model.id, name: model.name, reasoning: model.reasoning, contextWindow: model.contextWindow,
                                        maxTokens: model.maxTokens, input: model.input ?? [], pricing: pricing,
                                        limit: model.limit.map { .init(label: $0.label, resetsAt: $0.resetsAt) },
                                        speeds: model.speeds ?? [])
            })
        }, reasoningLevels: catalog.reasoningLevels)
    }
}

extension ChannelProfile {
    static func list(_ list: ChannelsWire.ProfilesList) -> [ChannelProfile] {
        list.profiles.map { profile in
            ChannelProfile(id: profile.id, name: profile.name, main: profile.main, reasoning: profile.reasoning,
                         speed: profile.speed ?? ChannelModelSpeed.standard,
                         fallbacks: profile.fallbacks ?? [],
                         memoryModel: profile.memoryModel, memoryReasoning: profile.memoryReasoning, guidance: profile.guidance,
                         pool: profile.pool.map { PoolModel(model: $0.model, useFor: $0.useFor) },
                         isDefault: profile.default == true || profile.id == list.defaultId)
        }
    }
}

extension ChannelProfileDraft {
    /// The `profile` of `profiles.save`.
    var wire: JSONValue {
        var fields: [String: JSONValue] = [
            "id": .string(id.trimmingCharacters(in: .whitespacesAndNewlines)),
            "name": .string(name.trimmingCharacters(in: .whitespacesAndNewlines)),
            "main": .string(main),
            "reasoning": .string(reasoning),
            "speed": .string(speed),
            "memoryReasoning": .string(memoryReasoning),
            "pool": .array(pool.filter { !$0.model.isEmpty }.map { entry in
                var item: [String: JSONValue] = ["model": .string(entry.model)]
                let useFor = entry.useFor.trimmingCharacters(in: .whitespacesAndNewlines)
                if !useFor.isEmpty { item["useFor"] = .string(useFor) }
                return .object(item)
            }),
            "guidance": .string(guidance),
        ]
        if !fallbackModels.isEmpty { fields["fallbacks"] = .array(fallbackModels.map(JSONValue.string)) }
        fields["memoryModel"] = memoryModel.isEmpty || memoryModel == Self.activeMainModel ? JSONValue.null : JSONValue.string(memoryModel)
        return .object(fields)
    }
}
