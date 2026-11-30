import Foundation
import WovenProtocol

// How a session or a bot names a session's model, thinking level and
// permission mode: by the runtime's id or its name, in its own words.
// Runtimes call the thinking level the reasoning or effort level too, so a
// tool takes it under any of those names.

extension Arguments {
  /// The argument names a tool takes the thinking level under, one setting.
  static let thinkingNames = ["thinking", "reasoning", "effort"]

  /// The thinking level, under whichever name it was given.
  func thinkingLevel() throws -> String? {
    let given = Self.thinkingNames.compactMap { name in optionalString(name).flatMap { $0.isEmpty ? nil : $0 } }
    guard Set(given.map(ChoiceMatch.key)).count <= 1 else {
      throw ToolFailure("`thinking`, `reasoning` and `effort` are one setting, the thinking level. Give it once.")
    }
    return given.first
  }

  /// The model, thinking level and permission mode asked for, as given.
  func sessionChoices() throws -> SessionChoices {
    func value(_ key: String) -> String? { optionalString(key).flatMap { $0.isEmpty ? nil : $0 } }
    return SessionChoices(model: value("model"), thinking: try thinkingLevel(), permission: value("permission"))
  }
}

enum ChoiceMatch {
  /// What two names compare by: letters and digits only, in lowercase, so
  /// "Extra high", "extra-high" and "EXTRA_HIGH" are one name.
  static func key(_ name: String) -> String {
    String(name.lowercased().unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) }.map(Character.init))
  }

  /// The id of the option `asked` names: the one with that id, else the
  /// only one whose id or name it is, else the only one whose id or name
  /// contains it ("6.2 sol" for "gpt-6.2-sol"). Names may repeat (OpenCode's
  /// providers), so one that fits several is refused with them listed.
  /// `what` names the setting in a failure, which lists the options.
  static func resolve(_ asked: String, in options: [SessionOption], what: String) throws -> String {
    if let exact = options.first(where: { $0.id == asked }) { return exact.id }
    let wanted = key(asked)
    for name in [wanted] + (spoken[wanted].map { [$0] } ?? []) {
      let named = options.filter { key($0.id) == name || key($0.name) == name }
      if named.count == 1 { return named[0].id }
      if named.count > 1 { throw ambiguous(asked, named, what) }
    }
    let containing = wanted.isEmpty ? [] : options.filter { key($0.id).contains(wanted) || key($0.name).contains(wanted) }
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
  static func spokenID(_ asked: String) -> String? { spoken[key(asked)] }

  /// Options as a failure lists them: each id, with its name where that differs.
  static func listed(_ options: [SessionOption]) -> String {
    options.map { $0.name.isEmpty || $0.name == $0.id ? $0.id : "\($0.id) (\($0.name))" }.joined(separator: ", ")
  }
}

extension SessionManager {
  /// `asked` by the runtime's own ids, checked against what `kind` last
  /// reported on this machine, else on any. A setting whose options no
  /// machine has reported yet is left as given, for the runtime to take or
  /// refuse. A thinking level goes with `model`, else with the model the
  /// session has (`current`): a model known to offer none takes none.
  nonisolated func resolve(_ asked: SessionChoices, kind: RuntimeKind, current: String?) throws -> SessionChoices {
    let offered = configurations.configuration(kind)
    var result = asked
    if let model = asked.model, let models = offered?.models, !models.isEmpty {
      result.model = try ChoiceMatch.resolve(model, in: models, what: "\(kind.rawValue) model")
    }
    if let thinking = asked.thinking, let model = result.model ?? current ?? offered?.model {
      if let levels = thinkingLevels(kind, model: model) {
        guard !levels.isEmpty else { throw ToolFailure("\(model) has no thinking levels to choose from.") }
        result.thinking = try ChoiceMatch.resolve(thinking, in: levels, what: "thinking level for \(model)")
      } else {
        // A model that has not run yet: its level is named as the runtime's
        // other models name theirs, else as people say it, and the runtime
        // takes or refuses it as the session starts.
        let known = configurations.allThinkingLevels(kind)
        result.thinking = (try? ChoiceMatch.resolve(thinking, in: known, what: "thinking level"))
          ?? ChoiceMatch.spokenID(thinking) ?? thinking
      }
    }
    if let permission = asked.permission, let modes = offered?.permissionModes, !modes.isEmpty {
      result.permission = try ChoiceMatch.resolve(permission, in: modes, what: "\(kind.rawValue) permission mode")
    }
    return result
  }

  /// The thinking levels `model` offers, as it last reported them here or on
  /// any machine; nil while it has not run.
  nonisolated func thinkingLevels(_ kind: RuntimeKind, model: String) -> [SessionOption]? {
    let offered = configurations.configuration(kind)
    return configurations.thinkingLevels(kind, model: model) ?? (model == offered?.model ? offered?.thinkingLevels : nil)
  }
}
