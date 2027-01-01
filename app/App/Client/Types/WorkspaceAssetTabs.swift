import Foundation
import WovenProtocol

/// The first successful list is the library already on this Mac. Only a
/// newly arrived creation opens a tab, never an edit, reordering or restore.
struct ArtifactArrivals {
  private var seen: Set<String> = []
  private var loaded = false
  private let started: Date

  init(started: Date = Date()) { self.started = started }

  mutating func newTabs(in artifacts: [Artifact]) -> [(id: String, chat: String)] {
    defer { loaded = true }
    // The list is newest first. Select the newest creation last.
    return artifacts.reversed().compactMap { artifact in
      guard seen.insert(artifact.id).inserted, loaded, artifact.createdAt >= started,
            !artifact.trashed, let chat = artifact.creatorChat else { return nil }
      return (artifact.id, chat)
    }
  }
}

/// A browser action holds just its strip, but desktop input needs the Mac
/// to itself. A rejected action never releases a running action’s slot.
struct AutomationAccess {
  enum Target: Hashable { case browser(ChatAssetStrips.Owner), computer }
  private var active: Set<Target> = []

  mutating func begin(_ target: Target) -> Bool {
    guard !active.contains(.computer), target != .computer || active.isEmpty else { return false }
    return active.insert(target).inserted
  }

  mutating func end(_ target: Target) { active.remove(target) }
}

/// The primary panel shows one strip at a time. A page can keep working in
/// another strip without changing which strip the window shows.
struct ChatAssetStrips {
  enum Owner: Hashable {
    case draft, chat(String), unassigned

    /// Agents outside Woven have no chat. They share a dedicated browser,
    /// never a chat's tabs, the draft, or the person's unassigned tabs.
    static let outside = Self.chat(BrowserTab.outsideOwner)

    init(caller: String?) {
      self = caller.map(Self.chat) ?? .outside
    }

    init(savedSession: String?) {
      self = savedSession.map(Self.chat) ?? .unassigned
    }

    var sessionID: String? {
      if case .chat(let id) = self { return id }
      return nil
    }
  }

  var current = Owner.draft
  private var strips: [Owner: WorkspaceAssetTabs] = [:]
  subscript(owner: Owner) -> WorkspaceAssetTabs {
    get { strips[owner] ?? WorkspaceAssetTabs() }
    set { strips[owner] = newValue.tabs.isEmpty ? nil : newValue }
  }

  mutating func openNote(_ id: String, for target: Owner, automatic: Bool = false) throws {
    // Don't interrupt the person working in an open tab. A hidden chat
    // still selects its new document for their return.
    if automatic, target == current, self[target].isPresented {
      guard self[target].noteIDs.count < WorkspaceAssetTabs.maximumNotes else { throw WorkspaceAssetTabs.Capacity.notes }
      self[target].add(.note(id))
    } else {
      try self[target].open(.note(id))
    }
  }

  func owner(of id: UUID) -> Owner? {
    strips.first { $0.value.tabs.contains(.browser(id)) }?.key
  }

  func contains(_ tab: WorkspaceAssetTabs.Tab) -> Bool {
    strips.values.contains { $0.tabs.contains(tab) }
  }

  mutating func removeEverywhere(_ tab: WorkspaceAssetTabs.Tab) {
    for owner in strips.keys where self[owner].tabs.contains(tab) { self[owner].close(tab) }
  }

  mutating func restore(_ id: UUID, to owner: Owner) {
    if self[owner].tabs.contains(.browser(id)) { return }
    if let previous = self.owner(of: id) { self[previous].close(.browser(id)) }
    self[owner].add(.browser(id))
  }

  /// The agent may already have opened pages by the time startChat returns.
  mutating func startChat(_ id: String) -> [UUID] {
    guard var draft = strips.removeValue(forKey: .draft) else { return [] }
    let browsers = draft.browserIDs
    let opened = self[.chat(id)]
    for tab in opened.tabs { draft.add(tab) }
    if opened.isPresented, let selected = opened.selected { draft.select(selected) }
    self[.chat(id)] = draft
    return browsers
  }
}

/// Tab order, selection and visibility for one chat on this Mac.
public struct WorkspaceAssetTabs: Equatable, Sendable {
  public enum Tab: Hashable, Identifiable, Sendable {
    case note(String)
    case browser(UUID)
    case document(String)
    public var id: String {
      switch self {
      case .note(let id): "note:" + id
      case .browser(let id): "browser:" + id.uuidString
      case .document(let id): "document:" + id
      }
    }
  }
  public static let maximumNotes = 10
  public static let maximumBrowsers = 10
  public static let maximumDocuments = 8
  public private(set) var tabs: [Tab] = []
  public private(set) var selected: Tab?
  public private(set) var isPresented = false
  public init() {}
  public var noteIDs: [String] { tabs.compactMap { if case .note(let id) = $0 { id } else { nil } } }
  public var browserIDs: [UUID] { tabs.compactMap { if case .browser(let id) = $0 { id } else { nil } } }
  public var documentIDs: [String] { tabs.compactMap { if case .document(let id) = $0 { id } else { nil } } }
  public var selectedNoteID: String? { if case .note(let id) = selected { id } else { nil } }

  public mutating func open(_ tab: Tab) throws {
    if !tabs.contains(tab) {
      switch tab {
      case .note where noteIDs.count >= Self.maximumNotes: throw Capacity.notes
      case .browser where browserIDs.count >= Self.maximumBrowsers: throw Capacity.browsers
      case .document where documentIDs.count >= Self.maximumDocuments: throw Capacity.documents
      default: tabs.append(tab)
      }
    }
    select(tab)
  }
  /// Puts a tab at the end of the strip without choosing it or showing the strip.
  public mutating func add(_ tab: Tab) {
    if !tabs.contains(tab) { tabs.append(tab) }
  }
  public mutating func select(_ tab: Tab) {
    guard tabs.contains(tab) else { return }
    selected = tab; isPresented = true
  }
  public mutating func close(_ tab: Tab) {
    guard let index = tabs.firstIndex(of: tab) else { return }
    tabs.remove(at: index)
    if selected == tab { selected = tabs.isEmpty ? nil : tabs[min(index, tabs.count - 1)] }
    if tabs.isEmpty { isPresented = false }
  }
  public mutating func hide() { isPresented = false }
  public enum Capacity: LocalizedError {
    case notes, browsers, documents
    public var errorDescription: String? {
      switch self {
      case .notes: "You have \(WorkspaceAssetTabs.maximumNotes) notes and apps open. Close one before opening another."
      case .documents: "You have \(WorkspaceAssetTabs.maximumDocuments) document tabs open. Close a document tab before opening another."
      case .browsers: "You have \(WorkspaceAssetTabs.maximumBrowsers) browser tabs open. Close a browser tab before opening another."
      }
    }
  }
}

public enum BrowserAddress {
  /// Explicit non-web schemes never become accidental searches or app launches.
  public static func destination(for input: String) -> URL? {
    let value = input.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !value.isEmpty else { return nil }
    if value == "about:blank" { return URL(string: value) }
    let hasSpace = value.contains(where: \.isWhitespace)
    let isHostPort = value.range(of: #"^(localhost|[a-zA-Z0-9.-]+):[0-9]+(?:/|$)"#, options: .regularExpression) != nil
    if !hasSpace, let parts = URLComponents(string: value), let scheme = parts.scheme, !isHostPort {
      guard ["http", "https"].contains(scheme.lowercased()), parts.host?.isEmpty == false else { return nil }
      return parts.url
    }
    if !hasSpace && (value.contains(".") || value.hasPrefix("localhost") || isHostPort) {
      let scheme = value.hasPrefix("localhost") || value.hasPrefix("127.0.0.1") ? "http" : "https"
      if let url = URL(string: scheme + "://" + value), url.host != nil { return url }
    }
    return search(for: value)
  }

  /// A selection is always a query, even if it looks like a URL.
  public static func search(for value: String) -> URL? {
    var search = URLComponents(string: "https://www.google.com/search")!
    search.queryItems = [URLQueryItem(name: "q", value: value)]
    // Search providers decode an unescaped plus as a space.
    search.percentEncodedQuery = search.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
    return search.url
  }
}
