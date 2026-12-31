import WovenProtocol

/// A chat's automatic name and the person's rename each have a single
/// newest-wins row. A rename always takes precedence, even when made on a
/// machine that has yet to receive the automatic name.
enum SessionTitle: String {
  case automatic, person

  private var prefix: String { rawValue + ":" }

  /// The title of session 's' in chat lists, Library search and channel moves.
  static let selection = "COALESCE(\(person.lookup), \(automatic.lookup), s.title)"

  private var lookup: String {
    "(SELECT title FROM session_titles WHERE id = '\(prefix)' || s.id AND deleted = 0)"
  }

  func save(_ title: String, for sessionID: String, initial: String? = nil, _ writer: Writer) throws {
    let id = prefix + sessionID
    let previous = try writer.row("session_titles", id)?.text("title") ?? initial
    guard previous != title else { return }
    try writer.put("session_titles", id: id, ["session_id": .text(sessionID), "title": .text(title)])
  }
}

extension Library {
  /// The first words and then the generated title. Neither writes the
  /// session row, so a read, pin or other change cannot undo the title.
  public func setAutomaticTitle(_ title: String, for sessionID: String) async throws {
    try await write { writer in
      guard let session = try writer.row("sessions", sessionID), !session.bool("deleted"),
            session.text("runtime") != RuntimeKind.channels.rawValue else { return }
      try SessionTitle.automatic.save(title, for: sessionID, writer)
    }
  }
}
