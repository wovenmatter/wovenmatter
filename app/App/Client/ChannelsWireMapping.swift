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

extension ChannelReplyIssue {
    init?(wire: String?) {
        switch wire {
        case "signIn": self = .signIn
        case "limit": self = .limit
        default: return nil
        }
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

    init(saved chat: SavedChannelChat) {
        self.init(conversationId: chat.conversationID, parentConversationId: chat.parentConversationID, forkedAt: nil,
                  title: chat.session.title, createdAt: chat.session.createdAt, isPinned: chat.session.pinned)
    }
}

extension ChannelDisplayEntry {
    init(_ entry: ChannelsWire.DisplayEntry) {
        self.init(id: entry.id, conversationId: entry.conversationId, isUser: entry.role == "user", text: entry.text,
                  createdAt: Date(timeIntervalSince1970: Double(entry.createdAt) / 1_000),
                  error: entry.error, issue: ChannelReplyIssue(wire: entry.issue), isStopped: entry.stopped == true,
                  visualReplies: (entry.visualReplies ?? []).enumerated().map { index, reply in
                      ConversationHTMLRenderReference(id: "\(entry.id):\(index)", title: reply.title, height: reply.height, width: reply.width,
                                                      digest: reply.digest)
                  },
                  attachments: entry.attachments ?? [])
    }

    /// A saved conversation's messages: what was said, a failure on the reply it ended, and a stop.
    static func saved(_ items: [SessionItem], conversationID: Int) -> [ChannelDisplayEntry] {
        var entries: [ChannelDisplayEntry] = []
        func entry(_ item: SessionItem, isUser: Bool, text: String, error: String? = nil, stopped: Bool = false) -> ChannelDisplayEntry {
            ChannelDisplayEntry(id: item.sequence, conversationId: conversationID, isUser: isUser, text: text,
                              createdAt: item.createdAt, error: error, issue: nil, isStopped: stopped)
        }
        for item in items.sorted(by: { $0.sequence < $1.sequence }) {
            switch item.content {
            case .userMessage(let text, let attachments):
                var shown = entry(item, isUser: true, text: text)
                shown.attachments = attachments
                entries.append(shown)
            case .assistantMessage(let text, let attachments):
                var shown = entry(item, isUser: false, text: text)
                shown.attachments = attachments
                entries.append(shown)
            case .toolCall: break
            case .visualReply(let reply):
                var shown = entry(item, isUser: false, text: "")
                shown.visualReplies = [ConversationHTMLRenderReference(id: item.id, title: reply.title, height: reply.height, width: reply.width,
                                                                       digest: reply.digest)]
                entries.append(shown)
            case .notice(let notice) where notice.kind == .interrupted:
                if let last = entries.last, !last.isUser {
                    entries[entries.count - 1].isStopped = true
                } else {
                    entries.append(entry(item, isUser: false, text: "", stopped: true))
                }
            // A report of a session the channel started is a message the channel was sent, not a failure.
            case .notice(let notice) where notice.kind == .subagentReport: break
            case .notice(let notice): entries.append(entry(item, isUser: false, text: "", error: notice.text))
            }
        }
        return entries
    }
}

extension ChannelConversationState {
    /// Adds or replaces entries by id, keeping first-seen order.
    static func merge(_ current: [ChannelDisplayEntry], _ incoming: [ChannelDisplayEntry]) -> [ChannelDisplayEntry] {
        var next = current
        var positions = Dictionary(next.enumerated().map { ($1.id, $0) }, uniquingKeysWith: { _, last in last })
        for entry in incoming {
            if let index = positions[entry.id] {
                next[index] = entry
            } else {
                positions[entry.id] = next.count
                next.append(entry)
            }
        }
        return next
    }

    /// The state an open starts from. Nothing carries over from before but messages still on
    /// their way: a run may have ended and the history window moved meanwhile.
    init(snapshot: ChannelsWire.ConversationSnapshot, pending: [Pending]) {
        self.init()
        entries = Self.merge([], snapshot.entries.map(ChannelDisplayEntry.init))
        running = snapshot.running
        streaming = snapshot.streaming
        let recorded = Set(entries.filter(\.isUser).map(\.text))
        self.pending = pending.filter { !recorded.contains($0.text) }
    }

    mutating func apply(_ event: ChannelsWire.StreamEvent) {
        switch event {
        case .run(let started):
            running = started
            if !started { streaming = nil }
        case .assistantStart(let text):
            streaming = text
        case .delta(let text):
            streaming = (streaming ?? "") + text
        case .entry(let wire):
            let entry = ChannelDisplayEntry(wire)
            if entry.isUser, let index = pending.firstIndex(where: { $0.text == entry.text }) {
                pending.remove(at: index)
            }
            entries = Self.merge(entries, [entry])
            if !entry.isUser { streaming = nil }
        case .error:
            break
        }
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
                                        limit: model.limit.map { .init(label: $0.label, resetsAt: $0.resetsAt) })
            })
        }, reasoningLevels: catalog.reasoningLevels)
    }
}

extension ChannelProfile {
    static func list(_ list: ChannelsWire.ProfilesList) -> [ChannelProfile] {
        list.profiles.map { profile in
            ChannelProfile(id: profile.id, name: profile.name, main: profile.main, reasoning: profile.reasoning,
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
