import Foundation
import WovenProtocol

/// Where the server finds what ships beside it: `harnesses/` (the catalog),
/// `adapters/` (the ACP adapters) and `default-agent/` (Pi Durable). The app points
/// `WOVEN_RESOURCES` at its bundled copy; a development build uses the
/// source tree it was built from.
public enum Resources {
  public static var root: URL {
    if let path = ProcessInfo.processInfo.environment["WOVEN_RESOURCES"] { return URL(fileURLWithPath: path, isDirectory: true) }
    // server/Sources/WovenServerCore/Resources.swift → the repository.
    var url = URL(fileURLWithPath: #filePath)
    for _ in 0..<4 { url.deleteLastPathComponent() }
    return url
  }

  package static var harnesses: URL { root.appendingPathComponent("harnesses", isDirectory: true) }
  package static var adapters: URL { root.appendingPathComponent("adapters", isDirectory: true) }
  package static var defaultAgent: URL { root.appendingPathComponent("default-agent", isDirectory: true) }
}

/// One harness as `harnesses/catalog.json` describes it: the one description
/// of the harnesses.
package struct Harness: Decodable, Sendable {
  package struct Install: Decodable, Sendable {
    package var command: String
    package var arguments: [String]?
  }

  /// What Woven runs the CLI through, and how the CLI's own help shows it has it.
  package struct Needs: Decodable, Sendable {
    package var arguments: [String]
    /// In the help those arguments print.
    package var shows: String
    /// What is missing without it, for people.
    package var name: String
  }

  package struct Authentication: Decodable, Sendable {
    package struct Method: Decodable, Sendable {
      package var id: String
      package var command: String
      package var acceptsInput: Bool?
      package var inputSecret: Bool?
      /// The sign-in Codex's app server runs (`account/login/start`'s type), in place of `command`.
      package var appServerLogin: String?
    }

    package var statusCommands: [String]
    package var signOutCommand: String?
    package var methods: [Method]?
  }

  package struct Mode: Decodable, Sendable {
    package var id: String
    package var name: String
  }

  package var id: String
  package var runtime: String
  package var displayName: String
  package var command: String
  package var arguments: [String]
  package var cliCommand: String?
  /// The package in `adapters/` whose `command` speaks ACP for it.
  package var adapterPackage: String?
  /// The npm package whose published version is the CLI's newest release; nil for what ships with Woven Matter.
  package var latestPackage: String?
  package var install: Install?
  package var update: Install?
  package var needs: Needs?
  /// The Homebrew casks and formulae that are this CLI: others share its name.
  package var homebrew: [String]?
  package var authentication: Authentication?
  package var permissionModes: [Mode]?
  package var defaultPermission: String?
  /// How much each permission mode lets through without the person, from 0
  /// (asks for anything that changes something) to 3 (asks for nothing), by
  /// mode id: what a chat session may give the sessions it starts
  /// (`PermissionRanks`). Nil for a harness with no modes, which asks for nothing.
  package var permissionRanks: [String: Int]?
  /// A message steered into a running turn leaves the tool calls in flight
  /// running (Codex's `turn/steer`), so a subagent's report may steer it.
  package var steersKeepingTools: Bool?

  package static func catalog() -> [Harness] {
    struct File: Decodable { var harnesses: [Harness] }
    guard let data = try? Data(contentsOf: Resources.harnesses.appendingPathComponent("catalog.json")),
          let file = try? JSONDecoder().decode(File.self, from: data) else { return [] }
    return file.harnesses
  }

  package static func named(_ runtime: RuntimeKind) -> Harness? {
    catalog().first { $0.runtime == runtime.rawValue }
  }
}
