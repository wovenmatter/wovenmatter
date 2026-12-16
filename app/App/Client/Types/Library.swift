import Foundation
import WovenProtocol

extension LibraryItemKind {
  var title: String {
    switch self {
    case .link: "Links"
    case .image: "Images"
    case .file: "Files"
    }
  }
}

/// Who sent a Library item: the person, or an agent or channel to them.
enum LibrarySender: String, Codable, CaseIterable, Sendable {
  case me, agents
  var title: String { self == .me ? "Sent by me" : "Sent to me" }
}

enum LibraryDateRange: String, CaseIterable, Identifiable, Sendable {
  case today, week, month, quarter, all
  var id: String { rawValue }
  var title: String {
    switch self {
    case .today: "Today"
    case .week: "Last 7 days"
    case .month: "Last 30 days"
    case .quarter: "Last 90 days"
    case .all: "All time"
    }
  }
  func start(now: Date = Date(), calendar: Calendar = .autoupdatingCurrent) -> Date? {
    let days: Int
    switch self {
    case .today: days = 0
    case .week: days = 6
    case .month: days = 29
    case .quarter: days = 89
    case .all: return nil
    }
    return calendar.date(byAdding: .day, value: -days, to: calendar.startOfDay(for: now))
  }
}

/// The Library's filters and search. An empty set is no filter: everything.
struct LibraryQuery: Equatable, Sendable {
  var sender: LibrarySender?
  var places: Set<LibraryPlace> = []
  var runtimes: Set<RuntimeKind> = []
  var kinds: Set<LibraryItemKind> = []
  var dateRange: LibraryDateRange = .all
  var search = ""
  var oldestFirst = false

  /// Whether anything narrows the list.
  var isFiltered: Bool {
    sender != nil || !places.isEmpty || !runtimes.isEmpty || !kinds.isEmpty || dateRange != .all
      || !search.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
  }
}

/// The runtimes the Agent type filter offers, in the order it lists them,
/// with channels as one.
enum LibraryAgentType {
  static let all: [RuntimeKind] = [.channels] + AgentRuntimeKind.presentationOrder.map(\.runtime)

  static func name(_ runtime: RuntimeKind) -> String {
    runtime == .channels ? "Channels" : AgentRuntimeKind(runtime: runtime)?.displayName ?? runtime.rawValue
  }
}

/// A link, image or file exchanged in a chat, as the Library lists it.
struct WorkspaceLibraryItem: Equatable, Identifiable, Sendable {
  let item: WovenProtocol.LibraryItem
  /// Where its chat is: "Channels", or the project and its folder.
  let placeName: String

  var id: String { item.id }
  var conversationID: String { item.sessionID }
  var messageID: String { item.sessionItemID }
  var conversationTitle: String { item.sessionTitle }
  var kind: LibraryItemKind { item.kind }
  var title: String { item.title }
  var sentAt: Date { item.sentAt }
  var sender: LibrarySender { item.fromPerson ? .me : .agents }
  var agentName: String { LibraryAgentType.name(item.runtime) }
  var attachment: Attachment? { item.attachment }
  /// A link's address, to open in the browser.
  var webURL: URL? { item.url.flatMap(URL.init(string:)) }
  /// One line under the title: a link's site, or a file's size.
  var detail: String {
    if let attachment = item.attachment {
      return ByteCountFormatter.string(fromByteCount: attachment.size, countStyle: .file)
    }
    guard let url = webURL, let host = url.host() else { return item.url ?? "" }
    return host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
  }
}

/// A Library request that failed, with a message for the person.
struct LibraryFailure: LocalizedError, Equatable, Sendable {
  let message: String
  var errorDescription: String? { message }
}
