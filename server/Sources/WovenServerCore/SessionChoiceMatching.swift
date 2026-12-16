import Foundation
import WovenProtocol

// How a session or a channel names a session's model, thinking level and
// permission mode: by the runtime's id or its name, in its own words.
// Runtimes call the thinking level the reasoning or effort level too, so a
// tool takes it under any of those names.

extension Arguments {
  /// The argument names a tool takes the thinking level under, one setting.
  package static let thinkingNames = ["thinking", "reasoning", "effort"]

  /// The thinking level, under whichever name it was given.
  package func thinkingLevel() throws -> String? {
    let given = Self.thinkingNames.compactMap { name in optionalString(name).flatMap { $0.isEmpty ? nil : $0 } }
    guard Set(given.map(ChoiceMatch.key)).count <= 1 else {
      throw ToolFailure("`thinking`, `reasoning` and `effort` are one setting, the thinking level. Give it once.")
    }
    return given.first
  }

  /// The model, thinking level and permission mode asked for, as given.
  package func sessionChoices() throws -> SessionChoices {
    func value(_ key: String) -> String? { optionalString(key).flatMap { $0.isEmpty ? nil : $0 } }
    return SessionChoices(model: value("model"), thinking: try thinkingLevel(), permission: value("permission"))
  }
}

package enum ChoiceMatch {
  /// What two names compare by: letters and digits only, in lowercase, so
  /// "Extra high", "extra-high" and "EXTRA_HIGH" are one name.
  package static func key(_ name: String) -> String {
    String(name.lowercased().unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) }.map(Character.init))
  }

  /// The id of the option `asked` names: the one with that id, else the
  /// only one whose id or name it is, else the only one whose id or name
  /// contains it ("6.2 sol" for "gpt-6.2-sol"). Names may repeat (OpenCode's
  /// providers), so one that fits several is refused with them listed.
  /// `what` names the setting in a failure, which lists the options.
  /// Without `partly`, only a whole id or name names one: a permission mode,
  /// where a near miss ("permissions" in "bypassPermissions") must not
  /// turn approvals off.
  package static func resolve(_ asked: String, in options: [SessionOption], what: String, partly: Bool = true) throws -> String {
    if let exact = options.first(where: { $0.id == asked }) { return exact.id }
    let wanted = key(asked)
    // How people say a level is for levels, which alone are matched in part.
    for name in [wanted] + (partly ? spoken[wanted].map { [$0] } ?? [] : []) {
      let named = options.filter { key($0.id) == name || key($0.name) == name }
      if named.count == 1 { return named[0].id }
      if named.count > 1 { throw ambiguous(asked, named, what) }
    }
    let containing = wanted.isEmpty || !partly ? [] : options.filter { key($0.id).contains(wanted) || key($0.name).contains(wanted) }
    if containing.count == 1 { return containing[0].id }
    if containing.count > 1 { throw ambiguous(asked, containing, what) }
    throw ToolFailure("There is no \(what) “\(asked)”. There are: \(listed(options)).")
  }

  private static func ambiguous(_ asked: String, _ options: [SessionOption], _ what: String) -> ToolFailure {
    ToolFailure("“\(asked)” could be more than one \(what): \(listed(options)). Give one of these ids.")
  }

  /// How people say a level that runtimes name in short ("Extra high" for
  /// Codex's and Claude Code's `xhigh`).
  private static let spoken = ["extrahigh": "xhigh", "veryhigh": "xhigh"]

  /// The short id of a level said in full, if it is one of those.
  package static func spokenID(_ asked: String) -> String? { spoken[key(asked)] }

  /// Options as a failure lists them: each id, with its name where that differs.
  package static func listed(_ options: [SessionOption]) -> String {
    options.map { $0.name.isEmpty || $0.name == $0.id ? $0.id : "\($0.id) (\($0.name))" }.joined(separator: ", ")
  }
}

extension ChoiceMatch {
  /// `asked` by the ids an open session's runtime offers it (`offered`, as
  /// its host shows it), refused when one is not among them. The thinking
  /// level is checked among the levels of the model it runs, so a new
  /// model's level is checked once that model runs.
  package static func resolve(_ asked: SessionChoices, in offered: SessionConfiguration, kind: RuntimeKind) throws -> SessionChoices {
    var result = asked
    if let model = asked.model, !offered.models.isEmpty {
      result.model = try resolve(model, in: offered.models, what: "\(kind.rawValue) model")
    }
    if let thinking = asked.thinking, let model = offered.model {
      guard !offered.thinkingLevels.isEmpty else { throw ToolFailure("\(model) has no thinking levels to choose from.") }
      result.thinking = try resolve(thinking, in: offered.thinkingLevels, what: "thinking level for \(model)")
    }
    if let permission = asked.permission, !offered.permissionModes.isEmpty {
      result.permission = try resolve(permission, in: offered.permissionModes, what: "\(kind.rawValue) permission mode", partly: false)
    }
    return result
  }
}

extension SessionManager {
  /// `asked` by the runtime's own ids where what `kind` last reported on
  /// this machine, else on any, names them, for a session not yet open; a
  /// name they do not settle is left as given. Its own runtime may offer
  /// other lists (OpenCode's depend on the folder), so its host checks them
  /// once it is open (`ChoiceMatch.resolve(_:in:kind:)`). A level goes with
  /// `model`, else the model the session would run (`current`); for a model
  /// that has not run, it is named as the runtime's other models name theirs,
  /// else as people say it.
  package nonisolated func named(_ asked: SessionChoices, kind: RuntimeKind, current: String?) -> SessionChoices {
    let offered = configurations.configuration(kind)
    var result = asked
    if let model = asked.model, let models = offered?.models,
       let id = try? ChoiceMatch.resolve(model, in: models, what: "model") {
      result.model = id
    }
    if let thinking = asked.thinking {
      let model = result.model ?? current ?? offered?.model
      let levels = model.flatMap { thinkingLevels(kind, model: $0) }.flatMap { $0.isEmpty ? nil : $0 }
        ?? configurations.allThinkingLevels(kind)
      result.thinking = (try? ChoiceMatch.resolve(thinking, in: levels, what: "thinking level"))
        ?? ChoiceMatch.spokenID(thinking) ?? thinking
    }
    if let permission = asked.permission, let modes = offered?.permissionModes,
       let id = try? ChoiceMatch.resolve(permission, in: modes, what: "permission mode", partly: false) {
      result.permission = id
    }
    return result
  }

  /// The thinking levels `model` offers, as it last reported them here or on
  /// any machine; nil while it has not run.
  package nonisolated func thinkingLevels(_ kind: RuntimeKind, model: String) -> [SessionOption]? {
    let offered = configurations.configuration(kind)
    return configurations.thinkingLevels(kind, model: model) ?? (model == offered?.model ? offered?.thinkingLevels : nil)
  }
}

extension SessionManager {
  /// The level a new chat with each model of `kind` would start with.
  nonisolated func newChatLevel(_ kind: RuntimeKind) -> @Sendable (String) async -> String? {
    { model in await self.newSessionChoices(kind, model: model).thinking }
  }

  /// Gives `given` to the session `host` runs, each named against what its
  /// runtime offers once it is open: the model and permission mode, then the
  /// thinking level among that model's own levels, then the speed, which is
  /// left alone where the model does not offer it. Returns what it runs with,
  /// and whether a turn was running. A choice it refused, or left without a
  /// word (OpenCode a variant its model lacks), fails, saying what it runs
  /// with now: the others may have taken.
  package nonisolated func choose(_ given: SessionChoices, kind: RuntimeKind, host: SessionHost,
                          inheriting: (@Sendable (String) async -> String?)? = nil) async throws
    -> (shown: SessionConfiguration, duringTurn: Bool) {
    // Opened first, so each name is checked against this session's own lists.
    var shown = try await host.configure(SessionChoices())
    var duringTurn = false
    func change(_ choices: SessionChoices) async throws {
      let changed = try await host.change(choices)
      shown = changed.shown
      duringTurn = duringTurn || changed.duringTurn
    }
    do {
      var asked = try ChoiceMatch.resolve(SessionChoices(model: given.model, permission: given.permission), in: shown, kind: kind)
      if !asked.isEmpty { try await change(asked) }
      if let thinking = given.thinking {
        asked.thinking = try ChoiceMatch.resolve(SessionChoices(thinking: thinking), in: shown, kind: kind).thinking
        try await change(SessionChoices(thinking: asked.thinking))
      } else if let inheriting, let model = shown.model, let level = await inheriting(model), shown.thinking != level,
                shown.thinkingLevels.contains(where: { $0.id == level }) {
        // Not asked for, so a refusal of it leaves the runtime's own level.
        try? await change(SessionChoices(thinking: level))
      }
      if let speed = given.speed, speed != shown.speed {
        if shown.speeds.contains(where: { $0.id == speed }) { asked.speed = speed }
        try await change(SessionChoices(speed: speed))
      }
      if let refused = refusal(asked, shown) { throw ToolFailure(refused) }
    } catch {
      let (now, running, pending) = await host.inEffect()
      let state = running ? "It runs \(summary(now)) now." : "Its runtime is not running; it starts with \(summary(now))."
      let later = pending.isEmpty ? "" : " It takes \(summary(pending)) as its runtime starts again."
      throw ToolFailure("\(kind.rawValue) did not take that. \(describe(error)) \(state)\(later)")
    }
    return (shown, duringTurn)
  }
}

private func summary(_ configuration: SessionConfiguration) -> String {
  ["model \(configuration.model ?? "unset")", "thinking level \(configuration.thinking ?? "unset")",
   "permission mode \(configuration.permission ?? "unset")"].joined(separator: ", ")
}

/// Choices still to take, as `summary` says them.
private func summary(_ choices: SessionChoices) -> String {
  [choices.model.map { "model \($0)" }, choices.thinking.map { "thinking level \($0)" },
   choices.permission.map { "permission mode \($0)" }].compactMap { $0 }.joined(separator: ", ")
}

/// What the runtime runs with instead of a choice asked, if it did not take one.
func refusal(_ asked: SessionChoices, _ taken: SessionConfiguration, onlyOffered: Bool = false) -> String? {
  let missed = [("model", asked.model, taken.model, taken.models),
                ("thinking level", asked.thinking, taken.thinking, taken.thinkingLevels),
                ("permission mode", asked.permission, taken.permission, taken.permissionModes),
                ("speed", asked.speed, taken.speed, taken.speeds)]
    .filter { _, asked, actual, options in
      asked != nil && asked != actual && (!onlyOffered || options.contains { $0.id == asked })
    }
  guard !missed.isEmpty else { return nil }
  return missed.map { "It runs \($0.0) \($0.2 ?? "unset") instead of \($0.1!)." }.joined(separator: " ")
}

/// An error as the caller reads it.
func describe(_ error: any Error) -> String {
  (error as? ToolFailure)?.description ?? ProtocolError(error).message
}

