import Foundation
import Synchronization
import WovenLibrary
import WovenProtocol

/// Hears the person's first message in each session.
package final class FirstMessageHook: Sendable {
  private let action = Mutex<(@Sendable (String, String) -> Void)?>(nil)

  package func set(_ value: @escaping @Sendable (_ sessionID: String, _ text: String) -> Void) { action.withLock { $0 = value } }
  package func tell(_ sessionID: String, _ text: String) { action.withLock { $0 }?(sessionID, text) }
}

/// Told when a turn of a runtime that keeps its own history ends, so its
/// usage is read soon.
package final class HistoryTurnHook: Sendable {
  private let action = Mutex<(@Sendable () -> Void)?>(nil)

  package init() {}
  package func set(_ value: @escaping @Sendable () -> Void) { action.withLock { $0 = value } }
  package func tell() { action.withLock { $0 }?() }
}

/// Names a new chat from the person's first message, the same way for every
/// runtime. A chat still untitled takes the message's first words at once.
/// Then, unless `titles.enabled` is turned off, a throwaway native session of
/// the title runtime (Codex, with `titles.model` and `titles.thinking`, by
/// default GPT-6 Luna at medium) is asked for a short title. A name the
/// person gives the chat always takes precedence. Without the title
/// runtime, as on a device, or when it fails, the first words stay.
package final class Titles: Sendable {
  /// How long the title runtime may take.
  package static let limit = Duration.seconds(90)

  private let library: Library
  private let sessions: SessionManager
  private let runtime: RuntimeKind?
  private let scratch: URL

  /// With no `runtime`, as on a device, a chat keeps its first words, with
  /// no model asked.
  package init(library: Library, sessions: SessionManager, runtime: RuntimeKind?, scratch: URL) {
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
    guard let session = try? await library.session(sessionID), session.runtime != .channels else { return }
    if ConversationTitles.isUntitled(session.title), let words = ConversationTitles.firstWords(text) {
      await save(words, for: sessionID)
    }
    if let generated = await title(for: text) { await save(generated, for: sessionID) }
  }

  private func save(_ title: String, for sessionID: String) async {
    do {
      try await library.setAutomaticTitle(title, for: sessionID)
    } catch {
      FileHandle.standardError.write(Data("woven-server: could not save automatic title for \(sessionID): \(error)\n".utf8))
    }
  }

  /// A title for a chat or channel thread from its first message. Nil when
  /// titles are off, the title runtime is missing, or it made none.
  package func title(for text: String) async -> String? {
    guard let runtime, await enabled(), let runtime = await sessions.runtime(runtime) else { return nil }
    guard let title = try? await generate(text, with: runtime), !title.isEmpty else {
      // Provider errors can include the prompt. Keep them out of the server log.
      FileHandle.standardError.write(Data("woven-server: the title runtime returned no usable title\n".utf8))
      return nil
    }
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
  package static func sanitize(_ raw: String) -> String {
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

  package static let instructions = """
    Generate a short title that helps the user recognize this conversation later.
    Return only JSON in this form: {"title":"..."}.
    Aim for 3 to 8 words and fewer than 40 characters.
    Name the main topic and requested outcome. Avoid workflow, tool, model or agent names unless they are the subject of the conversation.
    Do not claim completion. Do not include quotation marks within the title or end it with punctuation.
    Do not call tools or modify files.
    """
}
