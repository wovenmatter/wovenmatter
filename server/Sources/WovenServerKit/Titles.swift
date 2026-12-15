import Foundation
import Synchronization
import WovenLibrary
import WovenProtocol

/// Hears the person's first message in each session.
final class FirstMessageHook: Sendable {
  private let action = Mutex<(@Sendable (String, String) -> Void)?>(nil)

  func set(_ value: @escaping @Sendable (_ sessionID: String, _ text: String) -> Void) { action.withLock { $0 = value } }
  func tell(_ sessionID: String, _ text: String) { action.withLock { $0 }?(sessionID, text) }
}

/// Told when a turn of a runtime that keeps its own history ends, so its
/// usage is read soon.
final class HistoryTurnHook: Sendable {
  private let action = Mutex<(@Sendable () -> Void)?>(nil)

  func set(_ value: @escaping @Sendable () -> Void) { action.withLock { $0 = value } }
  func tell() { action.withLock { $0 }?() }
}

/// How a machine keeps its channels' usage counted across a purge and a move:
/// it reads its store first, hands a moving channel's place over with it,
/// and takes over the place of a channel that arrives before its tables do.
final class BotsUsageHook: Sendable {
  struct Actions: Sendable {
    /// Reads the store to its end; whether it could.
    var read: @Sendable () async -> Bool
    /// A channel's place, by its table prefix, after reading the store to its end; nil when it could not.
    var channelPlace: @Sendable (String) async -> String?
    /// Takes over a channel's place that came with it, by its table prefix.
    var installChannel: @Sendable (String, String) async throws -> Void
  }

  private let actions = Mutex<Actions?>(nil)

  func set(_ value: Actions) { actions.withLock { $0 = value } }
  /// With nothing counting usage on this machine there is nothing to read.
  func read() async -> Bool { await actions.withLock { $0 }?.read() ?? true }
  func channelPlace(prefix: String) async -> String? { await actions.withLock { $0 }?.channelPlace(prefix) }
  func installChannel(prefix: String, _ place: String) async throws { try await actions.withLock { $0 }?.installChannel(prefix, place) }
}

/// Names a new chat from the person's first message, the same way for every
/// runtime. A chat still untitled takes the message's first words at once.
/// Then, unless `titles.enabled` is turned off, a throwaway native session of
/// the title runtime (Codex, with `titles.model` and `titles.thinking`, by
/// default GPT-6 Luna at medium) is asked for a short title, which replaces
/// the chat's own unless it was renamed in the meantime. Without the title
/// runtime, or when it fails, the first words stay.
final class Titles: Sendable {
  /// How long the title runtime may take.
  static let limit = Duration.seconds(90)

  private let library: Library
  private let sessions: SessionManager
  private let runtime: RuntimeKind
  private let scratch: URL

  init(library: Library, sessions: SessionManager, runtime: RuntimeKind, scratch: URL) {
    self.library = library
    self.sessions = sessions
    self.runtime = runtime
    self.scratch = scratch
    sessions.firstMessages.set { [weak self] sessionID, text in
      guard let self else { return }
      Task { await self.name(sessionID, from: text) }
    }
  }

  private func name(_ sessionID: String, from text: String) async {
    guard var session = try? await library.session(sessionID), session.runtime != .bots else { return }
    if ConversationTitles.isUntitled(session.title), let words = ConversationTitles.firstWords(text),
       let named = try? await library.updateSession(sessionID, title: words) {
      session = named
    }
    guard await enabled(), let runtime = await sessions.runtime(runtime) else { return }
    let before = session.title
    guard let title = try? await generate(text, with: runtime), !title.isEmpty,
          let current = try? await library.session(sessionID), current.title == before else { return }
    _ = try? await library.updateSession(sessionID, title: title)
  }

  /// A title for a channel's thread from its first message, made as a chat's is; nil when
  /// titles are off, the title runtime is missing, or it made none.
  func title(for text: String) async -> String? {
    guard await enabled(), let runtime = await sessions.runtime(runtime),
          let title = try? await generate(text, with: runtime), !title.isEmpty else { return nil }
    return title
  }

  /// Generation is on until the person turns it off.
  private func enabled() async -> Bool {
    guard case .bool(let enabled)? = try? await library.setting(ConversationTitles.enabledSetting)?.value else {
      return ConversationTitles.enabledByDefault
    }
    return enabled
  }

  private func generate(_ text: String, with runtime: any Runtime) async throws -> String {
    let directory = scratch.appendingPathComponent("titles/\(UUID().uuidString.lowercased())", isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    func string(_ key: String) async -> String? {
      guard case .string(let value)? = try? await library.setting(key)?.value, !value.isEmpty else { return nil }
      return value
    }
    let choices = SessionChoices(model: await string(ConversationTitles.modelSetting) ?? ConversationTitles.defaultModel,
                                 thinking: await string(ConversationTitles.thinkingSetting) ?? ConversationTitles.defaultThinking)
    let live = try await runtime.open(RuntimeStart(sessionID: "title-" + UUID().uuidString.lowercased(),
                                                   directory: directory.path, nativeHandle: nil, choices: choices))
    let reply = Task { () -> String in
      var reply = ""
      for await event in live.events {
        switch event {
        case .text(let delta): reply += delta
        case .turnFinished, .exited, .nativeSessionGone: return reply
        default: continue
        }
      }
      return reply
    }
    let timeout = Task {
      try? await Task.sleep(for: Self.limit)
      reply.cancel()
      await live.stop()
    }
    defer { timeout.cancel() }
    try await live.send(Turn(text: Self.instructions + "\n\nFirst message:\n" + String(text.prefix(4000))))
    let raw = await reply.value
    await live.stop()
    return Self.sanitize(raw)
  }

  /// The title from the runtime's reply: its JSON `title`, else its first
  /// line, without quotes or a closing full stop, at most 50 characters.
  static func sanitize(_ raw: String) -> String {
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    func title(_ text: Substring) -> String? {
      guard let data = text.data(using: .utf8),
            let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
      return object["title"] as? String
    }
    var candidate = trimmed.split(whereSeparator: \.isNewline).first.map(String.init) ?? ""
    if let start = trimmed.firstIndex(of: "{"), let end = trimmed.lastIndex(of: "}"), start < end,
       let found = title(trimmed[start...end]) {
      candidate = found
    }
    let normalized = candidate.trimmingCharacters(in: CharacterSet(charactersIn: " `\"'“”\n\r\t"))
      .split(whereSeparator: \.isWhitespace).joined(separator: " ")
      .trimmingCharacters(in: CharacterSet(charactersIn: "."))
    guard normalized.count > 50 else { return normalized }
    return String(normalized.prefix(47)).trimmingCharacters(in: .whitespaces) + "…"
  }

  static let instructions = """
    Generate a short title that helps the user recognize this conversation later.
    Return only JSON in this form: {"title":"..."}.
    Aim for 3 to 8 words and fewer than 40 characters.
    Name the main topic and requested outcome. Avoid workflow, tool, model or agent names unless they are the subject of the conversation.
    Do not claim completion. Do not include quotation marks within the title or end it with punctuation.
    Do not call tools or modify files.
    """
}
