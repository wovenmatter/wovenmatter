import Foundation
import WovenProtocol

/// The token limits a server check reported for `models`, each a count of
/// tokens a person could also set.
public func reportedLimits(_ value: JSONValue?, models: [String]) -> [String: Int] {
  guard case .object(let fields)? = value else { return [:] }
  var limits: [String: Int] = [:]
  for model in models {
    guard let tokens = fields[model]?.int, LocalModelServer.Limit.range.contains(tokens) else { continue }
    limits[model] = tokens
  }
  return limits
}

/// The display names a server check reported for `models`: one line of at most 256
/// characters each, and none that only repeats the id.
public func reportedNames(_ value: JSONValue?, models: [String]) -> [String: String] {
  guard case .object(let fields)? = value else { return [:] }
  var names: [String: String] = [:]
  for model in models {
    guard let name = fields[model]?.string?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty, name != model,
          name.count <= 256, !name.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else { continue }
    names[model] = name
  }
  return names
}

/// The reasoning a server check reported for `models`: each model's efforts,
/// at most 16 names of up to 32 letters, digits, `-` or `_`, with a default
/// that is one of them.
public func reportedReasoning(_ value: JSONValue?, models: [String]) -> [String: LocalModelReasoning] {
  guard case .object(let fields)? = value else { return [:] }
  var reasoning: [String: LocalModelReasoning] = [:]
  for model in models {
    guard let entry = fields[model] else { continue }
    var efforts: [String] = []
    for case .string(let effort) in entry["efforts"]?.array ?? [] where !efforts.contains(effort) && efforts.count < 16
      && (1...32).contains(effort.count) && effort.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") }) {
      efforts.append(effort)
    }
    guard !efforts.isEmpty else { continue }
    func flag(_ key: String) -> Bool? { if case .bool(let value)? = entry[key] { value } else { nil } }
    reasoning[model] = LocalModelReasoning(efforts: efforts, defaultEffort: entry["defaultEffort"]?.string.flatMap { efforts.contains($0) ? $0 : nil },
                                           defaultEnabled: flag("defaultEnabled"), mandatory: flag("mandatory"))
  }
  return reasoning
}
