import Foundation
import Synchronization
import WovenProtocol

/// One conversation of a channel here, as it asks the person for secrets:
/// what `SessionHost` is for a session. The cards, the values and the
/// references stay in this server's memory; the channels runtime hears only
/// what the tool returns.
actor ChannelSecrets: SecretKeeper {
  let place: ChannelSecretCards.Place
  nonisolated let main: Bool
  private weak var cards: ChannelSecretCards?
  private var prompts: [Prompt] = []
  /// The conversation is gone from here: nothing opens or is used any more.
  private var ended = false
  package var secrets = SecretDesk()

  init(place: ChannelSecretCards.Place, main: Bool, cards: ChannelSecretCards) {
    self.place = place
    self.main = main
    self.cards = cards
  }

  package func takesSecrets(in turn: UUID?) -> Bool { !ended && isLive(turn) }
  private func isLive(_ turn: UUID?) -> Bool { cards?.isLive(turn, in: place) == true }
  package var usesSecrets: Bool { !ended }

  // No step here waits part way, so the actor itself is the lane.
  package func enter() async {}
  package func leave() {}

  package func secretAsked(_ prompt: Prompt) {
    prompts.append(prompt)
    show()
  }

  package func secretSettled(_ promptID: String) {
    prompts.removeAll { $0.id == promptID }
    show()
  }

  private func show() { cards?.show(ChannelPrompts(channelID: place.channelID, conversationID: place.conversationID, main: main, prompts: prompts)) }

  /// Closes the cards of turns that are over.
  func closeEnded() { clearSecrets { !isLive($0) } }

  /// The person's answer; no `values` declines.
  func answer(_ promptID: String, values: [String: String]?, local: Bool) async throws {
    closeEnded()
    if let values { return try await submitSecret(promptID, values: values, local: local) }
    guard secrets.holds(promptID) else { throw ProtocolError(.notFound, "This request has closed.") }
    finishSecret(promptID, ["status": .string("declined")])
  }

  /// The conversation, its channel or its place on this machine is gone.
  func end() {
    ended = true
    secrets.dropReferences()
    clearSecrets()
  }
}

/// The private cards of the channels that run here, by conversation.
final class ChannelSecretCards: Sendable {
  struct Place: Hashable, Sendable {
    let channelID: String
    let conversationID: Int
  }

  /// A chat's turn that asked for a secret, until it is over.
  private struct Turn: Sendable {
    let id = UUID()
    /// As the runtime names it. A turn taken up again after the runtime stopped
    /// keeps its name, so `id` tells the two apart.
    let name: Int
    let main: Bool
  }

  /// The chats a request to the runtime stops.
  private struct Hold: Sendable {
    let channelID: String
    /// One chat, by its id or as the main one; every chat of the channel when nil.
    var chat: Chat?
    /// They do not go on here: deleted, or their channel leaves.
    let ends: Bool

    enum Chat: Sendable { case main, conversation(Int) }

    init?(_ request: JSONValue) {
      guard let channelID = request["channelId"]?.string else { return nil }
      self.channelID = channelID
      switch request["type"]?.string {
      case "conversation.abort":
        chat = request["conversationId"]?.int.map(Chat.conversation) ?? .main
        ends = false
      case "thread.delete":
        guard let id = request["conversationId"]?.int else { return nil }
        chat = .conversation(id)
        ends = true
      case "channels.delete", "channels.purge", "channels.suspend", "channels.remove": ends = true
      default: return nil
      }
    }

    func covers(_ place: Place, main: Bool) -> Bool {
      guard place.channelID == channelID else { return false }
      return switch chat {
      case nil: true
      case .main: main
      case .conversation(let id): place.conversationID == id
      }
    }
  }

  private struct State {
    var keepers: [Place: ChannelSecrets] = [:]
    var turns: [Place: Turn] = [:]
    var open: [Place: ChannelPrompts] = [:]
    var holds: [UUID: Hold] = [:]
    var changed: (@Sendable (Place, _ main: Bool) -> Void)?
  }

  private let state = Mutex(State())

  func whenChanged(_ changed: @escaping @Sendable (Place, _ main: Bool) -> Void) { state.withLock { $0.changed = changed } }

  /// The conversation as it asks for a secret or uses one.
  func keeper(channelID: String, conversation: ChannelConversation) -> ChannelSecrets {
    let place = Place(channelID: channelID, conversationID: conversation.id)
    return state.withLock { state in
      if let keeper = state.keepers[place] { return keeper }
      let keeper = ChannelSecrets(place: place, main: conversation.isMain, cards: self)
      state.keepers[place] = keeper
      return keeper
    }
  }

  /// Every chat that waits on the person now.
  var open: [ChannelPrompts] { state.withLock { Array($0.open.values) } }

  /// What one chat has open now, which may be nothing.
  func open(in place: Place, main: Bool) -> ChannelPrompts {
    state.withLock { $0.open[place] } ?? ChannelPrompts(channelID: place.channelID, conversationID: place.conversationID, main: main, prompts: [])
  }

  fileprivate func show(_ chat: ChannelPrompts) {
    let place = Place(channelID: chat.channelID, conversationID: chat.conversationID)
    let changed = state.withLock { state in
      state.open[place] = chat.prompts.isEmpty ? nil : chat
      return state.changed
    }
    changed?(place, chat.main)
  }

  /// The person's answer, from their app.
  func answer(_ request: AnswerChannelSecret, local: Bool) async throws {
    let place = Place(channelID: request.channelID, conversationID: request.conversationID)
    guard let keeper = state.withLock({ $0.keepers[place] }) else { throw ProtocolError(.notFound, "This request has closed.") }
    try await keeper.answer(request.promptID, values: request.values, local: local)
  }

  // MARK: Turns

  /// The turn a `request_secret` call the runtime just sent came in. Every
  /// Woven call names its turn, by a number that grows from turn to turn: one
  /// of a later turn ends the turn that asked before it, and one of an earlier
  /// turn changes nothing. Nil for any other call, for an earlier turn, and in
  /// a chat being stopped.
  func turn(of call: JSONValue) -> UUID? {
    guard let channelID = call["channelId"]?.string, let name = call["turn"]?.int,
          let conversation = try? call["conversation"]?.decode(ChannelConversation.self) else { return nil }
    let asks = call["name"]?.string == "request_secret"
    let place = Place(channelID: channelID, conversationID: conversation.id)
    let (turn, before) = state.withLock { state -> (UUID?, ChannelSecrets?) in
      let last = state.turns[place]
      if let last, name <= last.name { return (asks && name == last.name ? last.id : nil, nil) }
      let held = state.holds.values.contains { $0.covers(place, main: conversation.isMain) }
      let turn = asks && !held ? Turn(name: name, main: conversation.isMain) : nil
      state.turns[place] = turn
      return (turn?.id, last == nil ? nil : state.keepers[place])
    }
    if let before { Task { await before.closeEnded() } }
    return turn
  }

  fileprivate func isLive(_ turn: UUID?, in place: Place) -> Bool {
    turn != nil && state.withLock { $0.turns[place]?.id } == turn
  }

  /// Before a request that stops chats goes to the runtime: closes their
  /// cards, and keeps new ones from opening until `release`. Nil for any
  /// other request, which it never holds up.
  func hold(for request: JSONValue) async -> UUID? {
    guard let hold = Hold(request) else { return nil }
    let id = UUID()
    let keepers = state.withLock { state in
      state.holds[id] = hold
      state.turns = state.turns.filter { !hold.covers($0.key, main: $0.value.main) }
      let stopped = state.keepers.filter { hold.covers($0.key, main: $0.value.main) }
      if hold.ends { for place in stopped.keys { state.keepers[place] = nil } }
      return Array(stopped.values)
    }
    for keeper in keepers { if hold.ends { await keeper.end() } else { await keeper.closeEnded() } }
    return id
  }

  func release(_ hold: UUID) { state.withLock { $0.holds[hold] = nil } }

  /// The runtime says a turn is over, or every turn of a channel
  /// (`turn.ended`), or it stopped: they are over at once, also for a call
  /// still being carried out, and their cards close. A reference a chat holds
  /// stays good in its later turns.
  func endTurns(_ ended: JSONValue? = nil) {
    let turn = ended?["turn"]
    let keepers = state.withLock { state in
      let over = state.turns.filter { place, live in
        guard let ended else { return true }
        guard place.channelID == ended["channelId"]?.string else { return false }
        return turn == nil || (place.conversationID == turn?["conversationId"]?.int && live.name == turn?["id"]?.int)
      }
      for place in over.keys { state.turns[place] = nil }
      return over.keys.compactMap { state.keepers[$0] }
    }
    guard !keepers.isEmpty else { return }
    Task { for keeper in keepers { await keeper.closeEnded() } }
  }
}
