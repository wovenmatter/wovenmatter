import Foundation
import UniformTypeIdentifiers
import WovenProtocol

// What the channels views show, as each machine's server reports it.

/// The state of one machine's channels runtime.
enum ChannelsState: Equatable, Sendable {
    /// No channels run there.
    case off
    case starting
    case ready
    /// The machine is offline, or its server does not answer.
    case unreachable
    case failed
}

struct ChannelSummary: Equatable, Identifiable, Sendable {
    struct ModelStatus: Equatable, Sendable {
        enum Kind: Equatable, Sendable {
            /// Out of usage, with no fallback left.
            case paused
            /// On a fallback until the main model's limit resets.
            case fallback
            /// Back on the main model.
            case returned
        }

        /// A provider limit the server observed. Only what the provider said.
        struct Limit: Equatable, Sendable {
            enum Kind: Equatable, Sendable { case fiveHour, weekly, credits, other }
            let model: String
            let account: String
            let kind: Kind
            /// Epoch milliseconds.
            let resetsAt: Double?
            let retryAt: Double
        }

        let kind: Kind
        /// Epoch milliseconds of the change.
        let at: Double?
        let primary: String?
        let active: String?
        let limits: [Limit]
    }

    let id: String
    let name: String
    /// The machine it runs on.
    let machineID: String
    let createdAt: Date
    var groupId: String?
    /// Stopped while it moves to another machine.
    var moving = false
    let profileId: String?
    let profileName: String?
    let defaultProfile: Bool
    let modelStatus: ModelStatus?
}

struct ChannelThread: Equatable, Identifiable, Sendable {
    let conversationId: Int
    let parentConversationId: Int?
    let forkedAt: Int?
    let title: String?
    let createdAt: Date
    let isPinned: Bool

    var id: Int { conversationId }
    var label: String {
        guard let title, !title.isEmpty else { return "Untitled thread" }
        return title
    }

    /// Pins first, then newest created. Replies never reorder.
    static func sorted(_ threads: [ChannelThread]) -> [ChannelThread] {
        threads.sorted { lhs, rhs in
            if lhs.isPinned != rhs.isPinned { return lhs.isPinned }
            if lhs.createdAt != rhs.createdAt { return lhs.createdAt > rhs.createdAt }
            return lhs.conversationId > rhs.conversationId
        }
    }
}

/// A channel's main chat or own thread, as the Inbox lists it.
struct ChannelChatSummary: Identifiable, Equatable, Sendable {
    let sessionID: String
    let target: ChannelTarget
    let kind: SavedChannelChat.Kind
    let title: String
    let channelName: String?
    let preview: String?
    let lastActivityAt: Date
    let unread: Bool
    /// Sort key for the latest settle action, or nil when the chat is unsettled.
    let settledOrder: String?
    /// Its place among those pinned in the Inbox, lowest first; 0 when not pinned there.
    let inboxPinOrder: Int64

    var id: String { sessionID }
}

struct ChannelGroup: Equatable, Identifiable, Sendable {
    let id: String
    let name: String
    var position: Int
}

/// Sidebar placement: every channel outside a group, then the groups in their stored
/// order. Within each list channels keep their stored order.
struct ChannelSidebarLayout: Equatable, Sendable {
    struct Row: Equatable, Identifiable, Sendable {
        let channel: ChannelSummary
        var id: String { channel.id }
    }

    struct Group: Equatable, Identifiable, Sendable {
        let group: ChannelGroup
        let rows: [Row]
        var id: String { group.id }
    }

    let groups: [Group]
    let ungrouped: [Row]

    /// Every row from top to bottom: the order Settings → Channels lists them in too.
    var rows: [Row] { ungrouped + groups.flatMap(\.rows) }

    /// `channels`, in any order, as `layout` places them.
    init(_ layout: ChannelsLayout, channels: [ChannelSummary]) {
        self.init(channels: Self.placed(channels, by: layout), groups: Self.groups(of: layout))
    }

    /// `channels` in the sidebar's order, each with its group.
    static func placed(_ channels: [ChannelSummary], by layout: ChannelsLayout) -> [ChannelSummary] {
        let place = Dictionary(layout.order.enumerated().map { ($1, $0) }, uniquingKeysWith: { first, _ in first })
        let groups = Set(layout.groups.map(\.id))
        return channels.sorted { lhs, rhs in
            (place[lhs.id] ?? .max, lhs.createdAt, lhs.id) < (place[rhs.id] ?? .max, rhs.createdAt, rhs.id)
        }.map { channel in
            var channel = channel
            channel.groupId = layout.groupOf[channel.id].flatMap { groups.contains($0) ? $0 : nil }
            return channel
        }
    }

    static func groups(of layout: ChannelsLayout) -> [ChannelGroup] {
        layout.groups.enumerated().map { ChannelGroup(id: $1.id, name: $1.name, position: $0) }
    }

    init(channels: [ChannelSummary], groups: [ChannelGroup]) {
        let known = Set(groups.map(\.id))
        self.groups = groups.sorted { ($0.position, $0.id) < ($1.position, $1.id) }.map { group in
            Group(group: group, rows: channels.filter { $0.groupId == group.id }.map { Row(channel: $0) })
        }
        ungrouped = channels.filter { $0.groupId.map(known.contains) != true }.map { Row(channel: $0) }
    }

    /// Every channel's id in the order shown after moving `channelID` one place up (-1) or down (1)
    /// in its own list. Nil when it is already at that end.
    func order(moving channelID: String, by offset: Int) -> [String]? {
        var lists = idLists
        guard let (l, i) = Self.locate(channelID, in: lists), lists[l].indices.contains(i + offset) else { return nil }
        lists[l].swapAt(i, i + offset)
        return lists.flatMap { $0 }
    }

    /// Every channel's id in the order shown after dropping `channelID` before or after `targetID` in
    /// the same list. Nil when they are not in the same list, or nothing would change.
    func order(moving channelID: String, to targetID: String, _ placement: DropPlacement) -> [String]? {
        var lists = idLists
        guard let (l, _) = Self.locate(channelID, in: lists), let (tl, _) = Self.locate(targetID, in: lists), l == tl,
              let moved = lists[l].moving(channelID, to: targetID, placement) else { return nil }
        lists[l] = moved
        return lists.flatMap { $0 }
    }

    /// The group to move `channelID` into, or `.some(nil)` for no group, when it is dropped beside
    /// `targetID` in another list. Nil within one list.
    func dropGroup(moving channelID: String, beside targetID: String) -> ChannelGroup?? {
        let lists = idLists
        guard let (l, _) = Self.locate(channelID, in: lists), let (tl, _) = Self.locate(targetID, in: lists),
              l != tl else { return nil }
        // Lists are the ungrouped channels, then each group.
        return .some(tl == 0 ? nil : groups[tl - 1].group)
    }

    /// Dropping `channelID` beside `targetID` changes these rows. A search leaves some out, and
    /// passing only those would look like nothing happened.
    func moves(_ channelID: String, beside targetID: String, _ placement: DropPlacement) -> Bool {
        order(moving: channelID, to: targetID, placement) != nil || dropGroup(moving: channelID, beside: targetID) != nil
    }

    func movesGroup(_ groupID: String, beside targetID: String, _ placement: DropPlacement) -> Bool {
        groups.map(\.id).moving(groupID, to: targetID, placement) != nil
    }

    /// Move up (-1) or down (1) past the next channel these rows show, which may not be the next
    /// one there is. It never changes the channel's group, even when the other's changed meanwhile.
    func step(_ channelID: String, by offset: Int) -> ChannelsLayoutEdit? {
        guard let (l, i) = Self.locate(channelID, in: idLists), idLists[l].indices.contains(i + offset) else { return nil }
        return .placeChannel(id: channelID, beside: idLists[l][i + offset], offset < 0 ? .before : .after)
    }

    func stepGroup(_ groupID: String, by offset: Int) -> ChannelsLayoutEdit? {
        guard let i = groups.firstIndex(where: { $0.id == groupID }), groups.indices.contains(i + offset) else { return nil }
        return .placeGroup(id: groupID, beside: groups[i + offset].id, offset < 0 ? .before : .after)
    }

    /// Each list's channel ids: the ungrouped channels, then each group's.
    private var idLists: [[String]] {
        ([ungrouped] + groups.map(\.rows)).map { $0.map(\.channel.id) }
    }

    /// The list and place in the list of `channelID`.
    private static func locate(_ channelID: String, in lists: [[String]]) -> (Int, Int)? {
        guard let l = lists.firstIndex(where: { $0.contains(channelID) }), let i = lists[l].firstIndex(of: channelID) else { return nil }
        return (l, i)
    }
}

/// What the Channels page shows for a search: the channels and threads whose name or last
/// message has the words, as chat lists search, in the sidebar's order. A thread that matches
/// brings its channel with it, and a group shows only with a channel in it.
struct ChannelSearchResults: Equatable, Sendable {
    let layout: ChannelSidebarLayout
    /// The threads that match, by channel, in the order the list has them.
    let threads: [String: [ChannelThread]]

    var isEmpty: Bool { layout.rows.isEmpty }

    /// The words searched for; nil when there are none, and the whole list shows.
    static func words(_ query: String) -> String? {
        let words = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return words.isEmpty ? nil : words
    }

    /// `threads` gives a channel's in any order; `lastMessage` is that of its main chat (nil) or a thread.
    init(_ words: String, channels: [ChannelSummary], groups: [ChannelGroup], threads: (String) -> [ChannelThread],
         lastMessage: (_ channelID: String, _ conversationID: Int?) -> String?) {
        func matches(_ fields: String?...) -> Bool {
            fields.contains { $0?.localizedCaseInsensitiveContains(words) == true }
        }
        var found: [String: [ChannelThread]] = [:]
        let shown = channels.filter { channel in
            let matching = threads(channel.id).filter { matches($0.label, lastMessage(channel.id, $0.conversationId)) }
            if !matching.isEmpty { found[channel.id] = ChannelThread.sorted(matching) }
            return !matching.isEmpty || matches(channel.name, lastMessage(channel.id, nil))
        }
        let held = Set(shown.compactMap(\.groupId))
        layout = ChannelSidebarLayout(channels: shown, groups: groups.filter { held.contains($0.id) })
        self.threads = found
    }
}

/// One thing the person did to the sidebar's groups or order. It says what they did, not the
/// layout that made, so it can be done again on a layout an agent or another window changed.
enum ChannelsLayoutEdit: Equatable, Sendable {
    /// The group the edit is about was removed.
    struct GroupGone: LocalizedError, Equatable {
        var errorDescription: String? { "That channel group is no longer there." }
    }

    case createGroup(id: String, name: String)
    case renameGroup(id: String, name: String)
    case deleteGroup(id: String)
    /// One place up (-1) or down (1).
    case stepGroup(id: String, by: Int)
    case placeGroup(id: String, beside: String, DropPlacement)
    /// To a group, or with nil out of its group.
    case setGroup(channelID: String, groupID: String?)
    /// One place up (-1) or down (1) in its list.
    case stepChannel(id: String, by: Int)
    /// Beside a channel of the same list; it does nothing once they are in different ones.
    case placeChannel(id: String, beside: String, DropPlacement)

    /// Changes only what the person did; `channels` are those the sidebar shows, in any order.
    func apply(to layout: inout ChannelsLayout, channels: [ChannelSummary]) throws {
        func index(_ id: String) -> Int? { layout.groups.firstIndex { $0.id == id } }
        switch self {
        case .createGroup(let id, let name):
            layout.groups.append(.init(id: id, name: name))
        case .renameGroup(let id, let name):
            guard let index = index(id) else { throw GroupGone() }
            layout.groups[index].name = name
        case .deleteGroup(let id):
            layout.groups.removeAll { $0.id == id }
            layout.groupOf = layout.groupOf.filter { $0.value != id }
        case .stepGroup(let id, let offset):
            guard let index = index(id), layout.groups.indices.contains(index + offset) else { return }
            layout.groups.swapAt(index, index + offset)
        case .placeGroup(let id, let target, let placement):
            guard let from = index(id), let to = index(target),
                  let groups = layout.groups.moving(layout.groups[from], to: layout.groups[to], placement) else { return }
            layout.groups = groups
        case .setGroup(let channelID, let groupID):
            // Its group stays when the one it was to go to is gone.
            if let groupID, index(groupID) == nil { throw GroupGone() }
            layout.groupOf[channelID] = groupID
        // Every channel shown then has its place, so moving one keeps the rest where they are.
        case .stepChannel(let id, let offset):
            if let order = ChannelSidebarLayout(layout, channels: channels).order(moving: id, by: offset) { layout.order = order }
        case .placeChannel(let id, let target, let placement):
            if let order = ChannelSidebarLayout(layout, channels: channels).order(moving: id, to: target, placement) { layout.order = order }
        }
    }
}

/// A text file on its way into a message. Channels take text files as message text,
/// and images as images (`ChannelDraftStore.Draft.images`).
struct ChannelAttachmentDraft: Equatable, Identifiable, Sendable {
    static let maxFileBytes = 80_000
    static let maxMessageCharacters = 100_000
    static let textExtensions: Set<String> = [
        "txt", "md", "csv", "json", "log", "xml", "yaml", "yml", "ts", "tsx", "js", "jsx", "py", "html", "css", "sh",
    ]

    enum Problem: LocalizedError, Equatable {
        case tooLarge, notText, binary
        var errorDescription: String? {
            switch self {
            case .tooLarge: "Attach text files smaller than 80 KB."
            case .notText: "Attach images, or text, code and CSV files. Other documents are not supported yet."
            case .binary: "This file contains binary data. Choose a text file."
            }
        }
    }

    let id: String
    let name: String
    let text: String
    let url: URL

    init(id: String = UUID().uuidString, name: String, text: String, url: URL) {
        self.id = id; self.name = name; self.text = text; self.url = url
    }

    static func read(_ url: URL) throws -> ChannelAttachmentDraft {
        let size = (try url.resourceValues(forKeys: [.fileSizeKey])).fileSize ?? 0
        if size > maxFileBytes { throw Problem.tooLarge }
        let fileExtension = url.pathExtension.lowercased()
        let isText = textExtensions.contains(fileExtension) || UTType(filenameExtension: fileExtension)?.conforms(to: .text) == true
        guard isText else { throw Problem.notText }
        let data = try Data(contentsOf: url)
        if data.contains(0) { throw Problem.binary }
        guard let text = String(data: data, encoding: .utf8) else { throw Problem.binary }
        return ChannelAttachmentDraft(name: url.lastPathComponent, text: text, url: url)
    }

    /// What the file chooser offers: images and the text files channels read.
    static let choosableTypes: [UTType] = [.image, .text, .sourceCode, .json, .xml, .yaml, .commaSeparatedText, .html, .shellScript]

    /// The message text for a draft and its attachments.
    static func message(draft: String, attachments: [ChannelAttachmentDraft]) -> String {
        ([draft.trimmingCharacters(in: .whitespacesAndNewlines)] + attachments.map { "Attached text file: \($0.name)\n\n\($0.text)" })
            .filter { !$0.isEmpty }
            .joined(separator: "\n\n")
    }
}

// MARK: - Models and profiles

struct ChannelPriceRates: Equatable, Sendable {
    let input: Double
    let output: Double
    let cacheRead: Double
    let cacheWrite: Double
}

struct ChannelModelPricing: Equatable, Sendable {
    enum Status: Equatable, Sendable { case listed, zero, unknown }
    struct Tier: Equatable, Sendable {
        let rates: ChannelPriceRates
        let inputTokensAbove: Double
    }
    let status: Status
    let rates: ChannelPriceRates?
    let tiers: [Tier]
}

struct ChannelModelOption: Equatable, Identifiable, Sendable {
    struct Limit: Equatable, Sendable {
        let label: String
        /// Epoch milliseconds.
        let resetsAt: Double?
    }
    let id: String
    let name: String
    let reasoning: Bool
    let contextWindow: Double
    let maxTokens: Double?
    let input: [String]
    let pricing: ChannelModelPricing?
    let limit: Limit?
    /// The speeds it offers, standard first; empty when it has only one.
    var speeds: [String]
}

enum ChannelModelSpeed {
    static let standard = "standard"
    /// Slowest first.
    private static let order = [standard, "fast", "ultrafast"]

    /// What two machines' sign-ins offer for one model, together.
    static func merged(_ one: [String], _ other: [String]) -> [String] {
        order.filter { one.contains($0) || other.contains($0) }
    }
}

struct ChannelProviderModels: Equatable, Identifiable, Sendable {
    let id: String
    let name: String
    /// How the provider is reached ("Subscription", "API key"), when known.
    let accessLabel: String?
    let models: [ChannelModelOption]
}

struct ChannelModelCatalog: Equatable, Sendable {
    var providers: [ChannelProviderModels]
    var reasoningLevels: [String]

    func isKnown(_ ref: String) -> Bool { Self.find(providers, ref) != nil }

    /// What `other`, another machine's list, has that this one lacks: a provider connected only
    /// there, a model only its list has, or a speed only its sign-in offers. For a model server
    /// seen only there, the name says which machine.
    mutating func add(_ other: ChannelModelCatalog, machine: String) {
        for provider in other.providers {
            if let index = providers.firstIndex(where: { $0.id == provider.id }) {
                let current = providers[index]
                let known = Set(current.models.map(\.id))
                let added = provider.models.filter { !known.contains($0.id) }
                let speeds = Dictionary(provider.models.map { ($0.id, $0.speeds) }, uniquingKeysWith: { first, _ in first })
                let models = current.models.map { model in
                    var model = model
                    model.speeds = ChannelModelSpeed.merged(model.speeds, speeds[model.id] ?? [])
                    return model
                }
                providers[index] = ChannelProviderModels(id: current.id, name: current.name, accessLabel: current.accessLabel,
                                                       models: models + added)
            } else {
                let name = provider.id.hasPrefix("local-server-") ? "\(provider.name) on \(machine)" : provider.name
                providers.append(ChannelProviderModels(id: provider.id, name: name, accessLabel: provider.accessLabel,
                                                     models: provider.models))
            }
        }
    }

    /// The speeds `ref` offers on any of the machines, standard first; empty when it has only one.
    static func speeds(_ providers: [ChannelProviderModels], _ ref: String) -> [String] {
        find(providers, ref)?.model.speeds ?? []
    }

    /// The speeds to choose from for a profile on `ref` that is at `chosen`: those `ref` offers and
    /// `chosen` itself, which is what is saved even while no sign-in here offers it.
    static func choices(_ providers: [ChannelProviderModels], _ ref: String, chosen: String) -> [String] {
        let offered = speeds(providers, ref)
        return chosen == ChannelModelSpeed.standard ? offered : ChannelModelSpeed.merged(offered, [ChannelModelSpeed.standard, chosen])
    }

    /// The speed's name, saying so when `ref` doesn't offer it.
    static func speedName(_ providers: [ChannelProviderModels], _ ref: String, _ speed: String) -> String {
        speed == ChannelModelSpeed.standard || speeds(providers, ref).contains(speed) ? speed.capitalized : "\(speed.capitalized) (not available)"
    }

    static func find(_ providers: [ChannelProviderModels], _ ref: String) -> (provider: ChannelProviderModels, model: ChannelModelOption)? {
        for provider in providers {
            if let model = provider.models.first(where: { "\(provider.id)/\($0.id)" == ref }) { return (provider, model) }
        }
        return nil
    }
}

/// A model's catalog facts. Prices are API list prices, never billing.
enum ChannelModelFacts {
    /// Catalog values as given, never rounded to $0. Only float noise past 10 digits goes.
    static func usd(_ value: Double) -> String {
        guard value != 0 else { return "$0" }
        let plain = Decimal(string: String(format: "%.9e", value)).map { "\($0)" } ?? "\(value)"
        return "$\(plain)"
    }

    static func tokens(_ value: Double) -> String {
        if value >= 1_000_000, value.truncatingRemainder(dividingBy: 1_000_000) == 0 { return "\(Int(value / 1_000_000))M" }
        if value >= 1000 { return "\(Int((value / 1000).rounded()))k" }
        return "\(Int(value))"
    }

    private static func rates(_ rates: ChannelPriceRates) -> String {
        "\(usd(rates.input)) in · \(usd(rates.output)) out · \(usd(rates.cacheRead)) cache read · \(usd(rates.cacheWrite)) cache write"
    }

    static func priceText(_ pricing: ChannelModelPricing?) -> String {
        guard let pricing else { return "API price unknown" }
        switch pricing.status {
        case .unknown: return "API price unknown"
        case .zero: return "API price listed as $0 (free or unpriced)"
        case .listed:
            guard let listed = pricing.rates else { return "API price unknown" }
            let tiered = pricing.tiers.isEmpty ? "" : " (other rates above set input sizes)"
            return "\(rates(listed)) per 1M tokens\(tiered)"
        }
    }

    static func tierTexts(_ pricing: ChannelModelPricing?) -> [String] {
        guard let pricing, pricing.status == .listed else { return [] }
        return pricing.tiers.map { "Above \(tokens($0.inputTokensAbove)) input tokens: \(rates($0.rates)) per 1M tokens" }
    }

    /// Price, capabilities, access and limit state of one model.
    static func text(_ providers: [ChannelProviderModels], _ ref: String) -> String {
        guard let (provider, model) = ChannelModelCatalog.find(providers, ref) else { return "Not signed in: no catalog details" }
        var parts = [priceText(model.pricing)]
        if model.contextWindow > 0 { parts.append("\(tokens(model.contextWindow)) context") }
        if let max = model.maxTokens, max > 0 { parts.append("\(tokens(max)) max output") }
        if !model.input.isEmpty { parts.append(model.input.joined(separator: ", ")) }
        if model.reasoning { parts.append("reasoning") }
        if let access = provider.accessLabel { parts.append(access) }
        if let limit = model.limit {
            let reset = limit.resetsAt.map { ms -> String in
                let formatter = DateFormatter()
                formatter.locale = Locale(identifier: "en_US_POSIX")
                formatter.timeZone = TimeZone(identifier: "UTC")
                formatter.dateFormat = "yyyy-MM-dd HH:mm"
                return "resets \(formatter.string(from: Date(timeIntervalSince1970: ms / 1000))) UTC"
            } ?? "reset unknown"
            parts.append("\(limit.label), \(reset)")
        }
        return parts.joined(separator: " · ")
    }
}

struct ChannelProfile: Equatable, Identifiable, Sendable {
    struct PoolModel: Equatable, Sendable {
        let model: String
        let useFor: String
    }
    let id: String
    let name: String
    let main: String
    let reasoning: String
    let speed: String
    let fallbacks: [String]
    let memoryModel: String?
    let memoryReasoning: String
    let guidance: String?
    let pool: [PoolModel]
    let isDefault: Bool
}

/// The profile editor's working copy.
struct ChannelProfileDraft: Equatable, Sendable {
    struct Fallback: Equatable, Identifiable, Sendable {
        let id: UUID
        var model: String
        init(id: UUID = UUID(), model: String = "") { self.id = id; self.model = model }
    }
    struct PoolEntry: Equatable, Identifiable, Sendable {
        let id: UUID
        var model: String
        var useFor: String
        init(id: UUID = UUID(), model: String = "", useFor: String = "") { self.id = id; self.model = model; self.useFor = useFor }
    }

    static let maxFallbacks = 5
    static let activeMainModel = "Use active main model"

    var id = ""
    var name = ""
    var main = ""
    var reasoning = "high"
    /// Only the person changes it: another main model keeps it, as the list of what models
    /// offer may be out of date.
    var speed = ChannelModelSpeed.standard
    var fallbacks: [Fallback] = []
    var memoryModel = ""
    var memoryReasoning = "medium"
    var guidance = ""
    var pool: [PoolEntry] = []

    init(profile: ChannelProfile? = nil) {
        guard let profile else { return }
        id = profile.id; name = profile.name; main = profile.main; reasoning = profile.reasoning; speed = profile.speed
        fallbacks = profile.fallbacks.map { Fallback(model: $0) }
        memoryModel = profile.memoryModel ?? ""
        memoryReasoning = profile.memoryReasoning
        guidance = profile.guidance ?? ""
        pool = profile.pool.map { PoolEntry(model: $0.model, useFor: $0.useFor) }
    }

    var fallbackModels: [String] { fallbacks.map(\.model).filter { !$0.isEmpty } }
    var poolModels: [String] { pool.map(\.model).filter { !$0.isEmpty } }
    var fallbackProblem: String? {
        if fallbackModels.contains(main) { return "A fallback can't be the main model." }
        if Set(fallbackModels).count < fallbackModels.count { return "Each fallback can appear only once." }
        return nil
    }
    func canSave(isNew: Bool) -> Bool {
        !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !main.isEmpty
            && (!isNew || !id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty) && fallbackProblem == nil
    }
}

/// The banner's words for a channel's model status.
struct ChannelModelStatusText: Equatable, Sendable {
    enum Tone: Equatable, Sendable { case warning, error, success }
    let tone: Tone
    let title: String
    let lines: [String]

    static func localTime(_ ms: Double, timeZone: TimeZone) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US")
        formatter.timeZone = timeZone
        formatter.dateFormat = "EEE, h:mm a zzz"
        return formatter.string(from: Date(timeIntervalSince1970: ms / 1000))
    }

    /// What was hit, in the provider's own terms. Never names a window or reset it didn't report.
    static func limit(_ limit: ChannelSummary.ModelStatus.Limit) -> String {
        switch limit.kind {
        case .fiveHour: "Your \(limit.account) hit its 5-hour usage limit"
        case .weekly: "Your \(limit.account) hit its weekly usage limit"
        case .credits: "Your \(limit.account) ran out of credits"
        case .other: "This \(limit.account) ran out of usage"
        }
    }

    static func reset(_ limit: ChannelSummary.ModelStatus.Limit, timeZone: TimeZone) -> String {
        if let resets = limit.resetsAt { return "Resets \(localTime(resets, timeZone: timeZone))." }
        return "Reset time not reported; Woven Matter tries again around \(localTime(limit.retryAt, timeZone: timeZone))."
    }

    init(status: ChannelSummary.ModelStatus, channelName: String, timeZone: TimeZone = .current) {
        let primaryModel = status.primary ?? ""
        if status.kind == .returned {
            tone = .success
            title = "\(channelName) is back on \(primaryModel)."
            lines = ["Its usage limit reset, so it switched back from the fallback."]
            return
        }
        let limits = status.limits
        let primary = limits.first { $0.model == primaryModel } ?? limits.first
        let others = limits.filter { $0 != primary }
        var lines: [String] = []
        if let primary { lines.append(Self.reset(primary, timeZone: timeZone)) }
        for limit in others {
            let described = Self.limit(limit)
            lines.append("Fallback \(limit.model): \(described.prefix(1).lowercased())\(described.dropFirst()). \(Self.reset(limit, timeZone: timeZone))")
        }
        if status.kind == .paused {
            lines.append(others.isEmpty
                ? "\(channelName) is out of usage: this profile has no fallback. Add one under Settings → Channels → Profiles."
                : "\(channelName) is out of usage: every fallback is out too.")
        } else {
            lines.append("\(channelName) is now using \(status.active ?? primaryModel) until then.")
        }
        tone = status.kind == .paused ? .error : .warning
        title = primary.map { "\(Self.limit($0)) (\($0.model))." } ?? "\(primaryModel) is unavailable."
        self.lines = lines
    }
}

// MARK: - Channels and setup

struct DeletedChannel: Equatable, Identifiable, Sendable {
    let id: String
    let name: String
    let machineID: String
    let deletedAt: Date
}

struct ChannelPurgeResult: Equatable, Sendable {
    /// Why the channel's folder was not removed, when it was not.
    let environmentError: String?
}

struct ChannelOnboardingStatus: Equatable, Sendable {
    let mainModel: String
    let mainModelAvailable: Bool
    let signedIn: Bool
    let needed: Bool
}

/// A connection to one machine's server, as the cards that came over it know it.
@MainActor
protocol ChannelCardLink: AnyObject {
    var isConnected: Bool { get }
    /// Counts the connections made; a card holds only for the one it came over.
    var generation: Int { get }
    /// The machine that answers there.
    var connectedMachineID: String? { get }
}

/// The chats that wait on the person, as each machine's server says, each
/// known only for as long as the connection it came over lasts. An answer
/// goes back over that same connection or nowhere.
@MainActor
struct ChannelCards<Link: ChannelCardLink> {
    private struct Source {
        let link: Link
        let generation: Int
        var chats: [ChannelPrompts]
    }

    private var sources: [String: Source] = [:]

    /// Everything open on a machine, over a connection just made or subscribed again.
    mutating func opened(_ chats: [ChannelPrompts], on machineID: String, over link: Link) {
        sources[machineID] = Source(link: link, generation: link.generation, chats: chats)
    }

    /// What one chat has open now.
    mutating func changed(_ chat: ChannelPrompts, on machineID: String) {
        sources[machineID]?.chats.removeAll { $0.channelID == chat.channelID && $0.conversationID == chat.conversationID }
        if !chat.prompts.isEmpty { sources[machineID]?.chats.append(chat) }
    }

    mutating func forget(_ machineID: String) { sources[machineID] = nil }

    /// The machine's connection, while it is still the one its cards came over.
    private func current(_ machineID: String?) -> Source? {
        guard let machineID, let source = sources[machineID], source.link.isConnected,
              source.link.generation == source.generation, source.link.connectedMachineID == machineID else { return nil }
        return source
    }

    /// The channel's chats that wait on the person, on the machine it runs on.
    func chats(of channelID: String, on machineID: String?) -> [ChannelPrompts] {
        current(machineID)?.chats.filter { $0.channelID == channelID } ?? []
    }

    /// What a channel's main chat (nil) or thread waits on.
    func chat(channelID: String, conversationID: Int?, on machineID: String?) -> ChannelPrompts? {
        chats(of: channelID, on: machineID).first { chat in conversationID.map { chat.conversationID == $0 } ?? chat.main }
    }

    /// Where the answer to a card a chat still has open goes; nil when it is
    /// closed, its machine is away, or the channel runs elsewhere by now.
    func link(answering promptID: String, channelID: String, conversationID: Int?, on machineID: String?) -> (link: Link, chat: ChannelPrompts)? {
        guard let source = current(machineID), let chat = chat(channelID: channelID, conversationID: conversationID, on: machineID),
              chat.prompts.contains(where: { $0.id == promptID }) else { return nil }
        return (source.link, chat)
    }
}
