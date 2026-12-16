import Foundation
import WovenLibrary
import WovenProtocol

// The PR loop's two tools. Everything else about pull requests an agent
// does with `gh`.

private func schema(_ properties: [String: JSONValue], required: [String] = []) -> JSONValue {
  .object(["type": .string("object"), "properties": .object(properties),
           "required": .array(required.map(JSONValue.string)), "additionalProperties": .bool(false)])
}

private let urlField: [String: JSONValue] = [
  "url": .object(["type": .string("string"),
                  "description": .string("The pull request's address, or a GitHub Actions run's (…/actions/runs/N).")]),
]

/// A pull request or run as the tools give it back.
private let watchShape = Shape([
  "url": Field.string, "title": Field.string, "state": Field.string, "checks": Field.string, "watching": Field.boolean,
  "next": Field.string,
], required: ["url", "state"])

private func fields(_ row: PullRequestRow, next: String? = nil) -> [String: JSONValue?] {
  let link = row.link
  return ["url": .string(link.url), "title": .text(link.title), "state": .string(link.state.rawValue),
          "checks": link.checks.map { .string($0.rawValue) }, "watching": .bool(link.watching), "next": next.map(JSONValue.string)]
}

let pullRequestTools: [WovenTool] = [
  WovenTool(
    name: "watch_pull_request",
    description: "Watch a pull request, or a GitHub Actions run such as a release, so news of it wakes this chat; returns its state and what to do next.\nA pull request wakes you when a check fails, every check passes, it conflicts with its base, anyone but your own GitHub account comments or reviews, or someone else merges it. A run wakes you once, when it finishes. Do not wait on CI or poll with `gh pr checks --watch` or `gh run watch`: end your turn. Pull requests you open with `gh pr create` are linked to this chat already.",
    input: schema(urlField, required: ["url"]),
    output: watchShape.schema,
    forChannels: false,
    run: { call in
      let session = try await call.watchingSession()
      if let forwarded = try await call.forward(to: session.machineID) { return forwarded }
      guard let watcher = try call.machine.pullRequests else { throw ToolFailure("This machine cannot watch pull requests.") }
      let (row, next) = try await watcher.watch(sessionID: session.id, url: try call.arguments.string("url"))
      return watchShape.result(fields(row, next: next))
    }),
  WovenTool(
    name: "unwatch_pull_request",
    description: "Stop watching a pull request or run; it stays linked to this chat.",
    input: schema(urlField, required: ["url"]),
    output: watchShape.schema,
    forChannels: false,
    run: { call in
      let session = try await call.watchingSession()
      if let forwarded = try await call.forward(to: session.machineID) { return forwarded }
      guard let watcher = try call.machine.pullRequests else { throw ToolFailure("This machine cannot watch pull requests.") }
      return watchShape.result(fields(try await watcher.unwatch(sessionID: session.id, url: try call.arguments.string("url"))))
    }),
]

private extension ToolRequest {
  /// The calling session, which watches.
  func watchingSession() async throws -> Session {
    guard let sessionID = caller.sessionID, let session = try await tools.library.session(sessionID) else {
      throw ToolFailure("Only an agent session can watch a pull request.")
    }
    return session
  }
}
