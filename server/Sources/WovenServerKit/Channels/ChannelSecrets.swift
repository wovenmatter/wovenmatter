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

  // Only a tool call of a running turn asks, so nothing but a stop refuses.
  package var takesSecrets: Bool { !ended && cards?.isHeld(place, main: main) == false }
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

  func decline(_ promptID: String) throws {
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
    var open: [Place: ChannelPrompts] = [:]
    var holds: [UUID: Hold] = [:]
    var changed: (@Sendable (Place) -> Void)?
  }

  private let state = Mutex(State())

  func whenChanged(_ changed: @escaping @Sendable (Place) -> Void) { state.withLock { $0.changed = changed } }

  /// The conversation as it asks for a secret or uses one.
  func keeper(channelID: String, conversationID: Int, main: Bool) -> ChannelSecrets {
    let place = Place(channelID: channelID, conversationID: conversationID)
    return state.withLock { state in
      if let keeper = state.keepers[place] { return keeper }
      let keeper = ChannelSecrets(place: place, main: main, cards: self)
      state.keepers[place] = keeper
      return keeper
    }
  }

  /// Every chat that waits on the person now.
  var open: [ChannelPrompts] { state.withLock { Array($0.open.values) } }

  /// What one chat has open now, which may be nothing.
  func open(in place: Place) -> ChannelPrompts {
    state.withLock { $0.open[place] } ?? ChannelPrompts(channelID: place.channelID, conversationID: place.conversationID, main: false, prompts: [])
  }

  fileprivate func show(_ chat: ChannelPrompts) {
    let place = Place(channelID: chat.channelID, conversationID: chat.conversationID)
    let changed = state.withLock { state in
      state.open[place] = chat.prompts.isEmpty ? nil : chat
      return state.changed
    }
    changed?(place)
  }

  /// The person's answer, from their app.
  func answer(_ request: AnswerChannelSecret, local: Bool) async throws {
    let place = Place(channelID: request.channelID, conversationID: request.conversationID)
    guard let keeper = state.withLock({ $0.keepers[place] }) else { throw ProtocolError(.notFound, "This request has closed.") }
    if let values = request.values {
      try await keeper.submitSecret(request.promptID, values: values, local: local)
    } else {
      try await keeper.decline(request.promptID)
    }
  }

  // MARK: Closing

  fileprivate func isHeld(_ place: Place, main: Bool) -> Bool {
    state.withLock { $0.holds.values.contains { $0.covers(place, main: main) } }
  }

  /// Before a request that stops chats goes to the runtime: closes their
  /// cards, and keeps new ones from opening until `release`. Nil for any
  /// other request, which it never holds up.
  func hold(for request: JSONValue) async -> UUID? {
    guard let hold = Hold(request) else { return nil }
    let id = UUID()
    let keepers = state.withLock { state in
      state.holds[id] = hold
      let stopped = state.keepers.filter { hold.covers($0.key, main: $0.value.main) }
      if hold.ends { for place in stopped.keys { state.keepers[place] = nil } }
      return Array(stopped.values)
    }
    for keeper in keepers { if hold.ends { await keeper.end() } else { await keeper.clearSecrets() } }
    return id
  }

  func release(_ hold: UUID) { state.withLock { $0.holds[hold] = nil } }

  /// The runtime stopped, or says which chats of a channel have a turn
  /// running (`runs.changed`): the cards of the others close. A reference a
  /// chat holds stays good in its later turns.
  func turnsEnded(besides runs: JSONValue? = nil) async {
    let keepers = state.withLock { Array($0.keepers.values) }
    let threads = Set((runs?["threads"]?.array ?? []).compactMap(\.int))
    for keeper in keepers {
      let place = keeper.place
      if let runs {
        guard place.channelID == runs["channelId"]?.string else { continue }
        if keeper.main ? runs["main"]?.bool == true : threads.contains(place.conversationID) { continue }
      }
      await keeper.clearSecrets()
    }
  }
}
