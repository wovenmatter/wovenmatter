import Foundation
import WovenProtocol

/// Defaults for new chats: saved per runtime, for every machine or one machine,
/// and captured once when a chat is created.
///
/// Each is the synced setting `agentDefaults.<runtime>` (every machine) or
/// `agentDefaults.<runtime>.<machineID>` (one machine), a JSON object with
/// `model`, `thinking`, `permission` and `tools`, any of them missing. A machine
/// with its own key uses it alone; one without follows the key for every machine.
///
/// A new chat takes each default that is set, and the rest from
/// `lastChoices.<runtime>`: the `model`, `thinking` and `permission` the
/// runtime was last used with on any machine, which the owning server writes
/// when the person starts a chat or changes a choice. Its thinking level is
/// taken only with its own model. `runtimeOptions.<runtime>` holds what the
/// runtime last reported on any machine (`RuntimeOptions`: its models, thinking
/// levels by model and permission modes), written by the server it reported to.
/// A chat's composer draws its choices with those before its owner says what
/// is in effect. Only servers write these two.
extension SettingsStore {
    static func agentDefaultsKey(_ runtime: AgentRuntimeKind, machineID: String?) -> String {
        RuntimeChoices.defaultsSetting(runtime.runtime, machineID: machineID)
    }

    /// What a new chat with `runtime` on `machineID` starts with, as its owner
    /// will choose it, with the options the runtime last reported on any machine.
    func newSessionSettings(runtime: RuntimeKind, machineID: String) -> SessionSettings? {
        let defaults = values[RuntimeChoices.defaultsSetting(runtime, machineID: machineID)]
            ?? values[RuntimeChoices.defaultsSetting(runtime)]
        let last = RuntimeChoices(values[RuntimeChoices.lastUsedSetting(runtime)])
        return sessionSettings(runtime: runtime, choices: RuntimeChoices(defaults).filled(from: last))
    }

    /// A chat's choices with the options its runtime last reported on any
    /// machine; nil when there are neither.
    func sessionSettings(runtime: RuntimeKind, choices: RuntimeChoices) -> SessionSettings? {
        let options = runtimeOptions[runtime]
        guard !choices.isEmpty || options != nil else { return nil }
        return SessionSettings(model: choices.model, thinking: choices.thinking, permission: choices.permission,
                               models: options?.models ?? [], thinkingLevels: options?.thinkingLevels(for: choices.model) ?? [],
                               permissionModes: options?.permissionModes ?? [])
    }

    /// Each runtime's `runtimeOptions` setting in `values`.
    static func runtimeOptions(in values: [String: WovenProtocol.JSONValue]) -> [RuntimeKind: RuntimeOptions] {
        var options: [RuntimeKind: RuntimeOptions] = [:]
        for runtime in AgentRuntimeKind.allCases.map(\.runtime) {
            options[runtime] = values[RuntimeOptions.setting(runtime)].flatMap { try? $0.decode(RuntimeOptions.self) }
        }
        return options
    }

    /// `machineID` nil reads the defaults for every machine.
    func agentSelectionDefaults(runtime: AgentRuntimeKind, machineID: String?) async throws -> AgentSelectionDefaults {
        let shared = selections(Self.agentDefaultsKey(runtime, machineID: nil)) ?? SessionSelections()
        guard let machineID else { return AgentSelectionDefaults(stored: shared, resolved: shared, usesShared: true) }
        guard let own = selections(Self.agentDefaultsKey(runtime, machineID: machineID)) else {
            return AgentSelectionDefaults(stored: SessionSelections(), resolved: shared, usesShared: true)
        }
        return AgentSelectionDefaults(stored: own, resolved: own, usesShared: false)
    }

    func saveAgentSelectionDefault(runtime: AgentRuntimeKind, machineID: String?, field: SessionSelectionField,
                                   selections: SessionSelections) async throws -> AgentSelectionDefaults {
        let key = Self.agentDefaultsKey(runtime, machineID: machineID)
        var value = self.selections(key) ?? SessionSelections()
        switch field {
        case .model:
            // A thinking level belongs to the model it was chosen for.
            if value.model != selections.model { value.thinking = nil }
            value.model = selections.model
        case .thinking: value.thinking = selections.thinking
        case .permission: value.permission = selections.permission
        case .tools: value.tools = selections.tools
        }
        try await set(key, to: Self.json(value, keepEmpty: machineID != nil))
        return try await agentSelectionDefaults(runtime: runtime, machineID: machineID)
    }

    /// Whether a machine follows the defaults for every machine. Keeping its own starts from those.
    func setAgentDefaultsSharing(runtime: AgentRuntimeKind, machineID: String, shared: Bool) async throws -> AgentSelectionDefaults {
        let key = Self.agentDefaultsKey(runtime, machineID: machineID)
        if shared {
            try await set(key, to: .null)
        } else {
            let common = selections(Self.agentDefaultsKey(runtime, machineID: nil)) ?? SessionSelections()
            try await set(key, to: Self.json(common, keepEmpty: true))
        }
        return try await agentSelectionDefaults(runtime: runtime, machineID: machineID)
    }

    /// The options a new chat with `runtime` on that machine can choose from: what the
    /// runtime last reported to that machine's server (this Mac's for every machine).
    /// `model` is not used; the levels are the current model's.
    func sessionOptions(runtime: AgentRuntimeKind, machineID: String?, machines: MachinesStore,
                        model: String?) async throws -> SessionSettings {
        let server = try machines.requireConnection(for: machineID)
        guard let configuration = try await server.call(GetRuntimeConfiguration(runtime: runtime.runtime)) else {
            throw RuntimeOptionsUnknown(runtime: runtime)
        }
        return SessionSettings(configuration)
    }

    private func selections(_ key: String) -> SessionSelections? {
        guard case .object(let fields)? = values[key] else { return nil }
        func string(_ name: String) -> String? { if case .string(let value)? = fields[name] { value } else { nil } }
        var tools: [String]?
        if case .array(let items)? = fields["tools"] {
            tools = items.compactMap { if case .string(let value) = $0 { value } else { nil } }
        }
        return SessionSelections(model: string("model"), thinking: string("thinking"), permission: string("permission"), tools: tools)
    }

    /// An empty choice for every machine unsets the key; a machine keeps `{}` to keep its own.
    private static func json(_ value: SessionSelections, keepEmpty: Bool) -> WovenProtocol.JSONValue {
        var fields: [String: WovenProtocol.JSONValue] = [:]
        if let model = value.model { fields["model"] = .string(model) }
        if let thinking = value.thinking { fields["thinking"] = .string(thinking) }
        if let permission = value.permission { fields["permission"] = .string(permission) }
        if let tools = value.tools { fields["tools"] = .array(tools.map { .string($0) }) }
        return fields.isEmpty && !keepEmpty ? .null : .object(fields)
    }
}

extension SessionSettings {
    /// Settings from a runtime's own choices and option lists.
    init(model: String?, thinking: String?, permission: String?, models: [SessionOption], thinkingLevels: [SessionOption],
         permissionModes: [SessionOption], commands: [SessionCommand] = []) {
        func metadata(_ options: [SessionOption]) -> [String: SessionOptionMetadata] {
            Dictionary(options.map { ($0.id, SessionOptionMetadata(name: $0.name, description: $0.detail)) },
                       uniquingKeysWith: { first, _ in first })
        }
        self.init(model: model, thinking: thinking, permission: permission, modelOptions: models.map(\.id),
                  thinkingLevels: thinkingLevels.map(\.id), permissionOptions: permissionModes.map(\.id),
                  modelOptionMetadata: metadata(models), thinkingOptionMetadata: metadata(thinkingLevels),
                  permissionOptionMetadata: metadata(permissionModes),
                  slashCommands: commands.map { SessionSlashCommand(name: $0.name, detail: $0.detail, argumentHint: $0.hint) })
    }

    init(_ configuration: SessionConfiguration) {
        self.init(model: configuration.model, thinking: configuration.thinking, permission: configuration.permission,
                  models: configuration.models, thinkingLevels: configuration.thinkingLevels,
                  permissionModes: configuration.permissionModes, commands: configuration.commands)
    }
}

/// The runtime has never reported its options on that machine.
struct RuntimeOptionsUnknown: LocalizedError {
    let runtime: AgentRuntimeKind
    var errorDescription: String? { "Start a chat with \(runtime.displayName) on this machine to see its options." }
}
