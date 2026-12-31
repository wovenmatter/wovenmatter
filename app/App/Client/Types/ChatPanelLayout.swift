import Foundation

public struct ChatPanelID: Hashable, Codable, Sendable, Identifiable {
  public static let primary = ChatPanelID(rawValue: "primary")

  public let rawValue: String

  public var id: String { rawValue }

  public init(rawValue: String) {
    self.rawValue = rawValue
  }
}

/// A channel's main chat or thread shown in a chat panel. The channel's runtime owns the
/// conversation; the panel only records which one is on screen.
public struct ChannelTarget: Hashable, Codable, Sendable {
  /// The ID of the machine whose runtime runs the channel.
  public var machineID: String
  public var channelID: String
  /// nil is the channel's main chat.
  public var conversationID: Int?
  /// Show the thread beside the main chat.
  public var showsThreadBesideMain: Bool

  public init(machineID: String, channelID: String, conversationID: Int? = nil, showsThreadBesideMain: Bool = false) {
    self.machineID = machineID
    self.channelID = channelID
    self.conversationID = conversationID
    self.showsThreadBesideMain = showsThreadBesideMain
  }

  /// The same main chat or thread, wherever its channel runs and however it shows.
  func isSameChat(as other: ChannelTarget) -> Bool {
    channelID == other.channelID && conversationID == other.conversationID
  }
}

public struct ChatPanel: Equatable, Sendable, Identifiable {
  public let id: ChatPanelID
  /// The view that shows the panel: a panel that becomes the primary one
  /// keeps its view, and so the reader's place in it.
  public private(set) var viewID: ChatPanelID
  public var conversationID: String?
  /// Mutually exclusive with `conversationID`.
  public var channelTarget: ChannelTarget?

  public init(id: ChatPanelID, conversationID: String?, channelTarget: ChannelTarget? = nil) {
    self.id = id
    viewID = id
    self.conversationID = conversationID
    self.channelTarget = channelTarget
  }

  /// This panel, in its view, as the primary one.
  func asPrimary() -> ChatPanel {
    var panel = ChatPanel(id: .primary, conversationID: conversationID, channelTarget: channelTarget)
    panel.viewID = viewID
    return panel
  }

  /// The machine the panel's chat or channel runs on now. A channel may have
  /// moved since the panel opened it, so its target's machine can be old.
  public func machineID(ofChannel: (String) -> String?, ofChat: (String) -> String?) -> String? {
    if let channelTarget { return ofChannel(channelTarget.channelID) }
    return conversationID.flatMap(ofChat)
  }
}

public struct ChatPanelFrame: Equatable, Sendable {
  public let x: Double
  public let y: Double
  public let width: Double
  public let height: Double

  public init(x: Double, y: Double, width: Double, height: Double) {
    self.x = x
    self.y = y
    self.width = width
    self.height = height
  }

  var minX: Double { x }
  var maxX: Double { x + width }
  var midX: Double { x + width / 2 }
  var minY: Double { y }
  var maxY: Double { y + height }
  var midY: Double { y + height / 2 }
}

public enum ChatPanelDirection: Sendable {
  case left
  case right
  case up
  case down
}

public struct ChatPanelFocusRequest: Equatable, Sendable {
  public let panelID: ChatPanelID
  public let generation: Int

  public init(panelID: ChatPanelID, generation: Int) {
    self.panelID = panelID
    self.generation = generation
  }
}

public enum ChatPanelMetrics {
  public static let dividerThickness = 0.5
  public static let maximumPanelCount = 5
}

/// Window-scoped chat layout state. It owns presentation only and deliberately
/// has no chat lifecycle dependency, so removing a panel cannot stop, archive,
/// close, or delete the conversation displayed in it.
public struct ChatPanelState: Equatable, Sendable {
  public private(set) var primary: ChatPanel
  public private(set) var auxiliaryRows: [[ChatPanel]]
  public private(set) var activePanelID: ChatPanelID
  public private(set) var assetPresented: Bool
  public private(set) var focusRequest: ChatPanelFocusRequest?

  private var focusGeneration: Int

  public init(primaryConversationID: String? = nil) {
    primary = ChatPanel(
      id: .primary,
      conversationID: primaryConversationID
    )
    auxiliaryRows = []
    activePanelID = .primary
    assetPresented = false
    focusRequest = nil
    focusGeneration = 0
  }

  public var panels: [ChatPanel] {
    [primary] + auxiliaryRows.flatMap { $0 }
  }

  public var panelCount: Int { panels.count }

  public var hasAuxiliaryPanels: Bool { !auxiliaryRows.isEmpty }

  public var activeConversationID: String? {
    panel(id: activePanelID)?.conversationID
  }

  public var activeChannelTarget: ChannelTarget? {
    panel(id: activePanelID)?.channelTarget
  }

  public func panel(id: ChatPanelID) -> ChatPanel? {
    panels.first { $0.id == id }
  }

  public func canClosePanel(_ panelID: ChatPanelID) -> Bool {
    panelID != .primary && panel(id: panelID) != nil
  }

  public func canAddPanel(from panelID: ChatPanelID) -> Bool {
    if auxiliaryRows.isEmpty {
      return panelID == .primary
    }
    guard panelID != .primary,
          panelCount < ChatPanelMetrics.maximumPanelCount,
          let location = auxiliaryLocation(of: panelID) else {
      return false
    }
    return auxiliaryRows[location.row].count == 1
  }

  @discardableResult
  public mutating func addPanel(
    from panelID: ChatPanelID,
    newPanelID: ChatPanelID,
    conversationID: String? = nil
  ) -> Bool {
    guard newPanelID != .primary,
          panel(id: newPanelID) == nil,
          canAddPanel(from: panelID) else {
      return false
    }

    assetPresented = false
    let panel = ChatPanel(
      id: newPanelID,
      conversationID: conversationID
    )

    if auxiliaryRows.isEmpty {
      auxiliaryRows = [[panel]]
    } else if auxiliaryRows.count == 1 {
      // Splitting the right column keeps the invoking panel in the lower row.
      auxiliaryRows.insert([panel], at: 0)
    } else if let location = auxiliaryLocation(of: panelID) {
      // A divided row preserves its invoking panel at the leading edge.
      auxiliaryRows[location.row].append(panel)
    } else {
      return false
    }

    activePanelID = newPanelID
    requestComposerFocus(for: newPanelID)
    return true
  }

  @discardableResult
  public mutating func closePanel(_ panelID: ChatPanelID) -> Bool {
    guard let location = auxiliaryLocation(of: panelID) else { return false }

    let wasActive = activePanelID == panelID
    auxiliaryRows[location.row].remove(at: location.column)

    if auxiliaryRows[location.row].isEmpty {
      auxiliaryRows.remove(at: location.row)
    }

    if wasActive {
      if auxiliaryRows.indices.contains(location.row) {
        let row = auxiliaryRows[location.row]
        activePanelID = row[min(location.column, row.count - 1)].id
      } else if let lastRow = auxiliaryRows.last {
        activePanelID = lastRow[min(location.column, lastRow.count - 1)].id
      } else {
        activePanelID = .primary
      }
    }
    return true
  }

  @discardableResult
  public mutating func activatePanel(_ panelID: ChatPanelID) -> Bool {
    guard panel(id: panelID) != nil else { return false }
    activePanelID = panelID
    return true
  }

  @discardableResult
  public mutating func replaceActiveConversation(with conversationID: String?) -> Bool {
    setConversation(conversationID, in: activePanelID)
  }

  @discardableResult
  public mutating func setConversation(
    _ conversationID: String?,
    in panelID: ChatPanelID
  ) -> Bool {
    updatePanel(panelID) {
      $0.conversationID = conversationID
      $0.channelTarget = nil
    }
  }

  @discardableResult
  public mutating func replaceActiveChannel(with target: ChannelTarget?) -> Bool {
    setChannel(target, in: activePanelID)
  }

  @discardableResult
  public mutating func setChannel(
    _ target: ChannelTarget?,
    in panelID: ChatPanelID
  ) -> Bool {
    updatePanel(panelID) {
      $0.channelTarget = target
      $0.conversationID = nil
    }
  }

  private mutating func updatePanel(
    _ panelID: ChatPanelID,
    _ change: (inout ChatPanel) -> Void
  ) -> Bool {
    if panelID == .primary {
      change(&primary)
      return true
    }
    guard let location = auxiliaryLocation(of: panelID) else { return false }
    change(&auxiliaryRows[location.row][location.column])
    return true
  }

  /// Shows the asset pane beside `panelID` alone, or else the active panel,
  /// which becomes the primary one.
  public mutating func presentAsset(beside panelID: ChatPanelID? = nil) {
    let panelID = panelID ?? activePanelID
    if panelID != .primary, let panel = panel(id: panelID) { primary = panel.asPrimary() }
    auxiliaryRows.removeAll()
    activePanelID = .primary
    assetPresented = true
  }

  public mutating func dismissAsset() {
    assetPresented = false
  }

  @discardableResult
  public mutating func navigate(
    _ direction: ChatPanelDirection
  ) -> ChatPanelID? {
    guard hasAuxiliaryPanels,
          !assetPresented,
          let destination = neighbor(from: activePanelID, direction: direction) else {
      return nil
    }
    activePanelID = destination
    requestComposerFocus(for: destination)
    return destination
  }

  public func normalizedFrames() -> [ChatPanelID: ChatPanelFrame] {
    guard hasAuxiliaryPanels else {
      return [.primary: ChatPanelFrame(x: 0, y: 0, width: 1, height: 1)]
    }

    var result: [ChatPanelID: ChatPanelFrame] = [
      .primary: ChatPanelFrame(x: 0, y: 0, width: 0.5, height: 1)
    ]
    let rowHeight = 1 / Double(auxiliaryRows.count)
    for (rowIndex, row) in auxiliaryRows.enumerated() {
      let columnWidth = 0.5 / Double(row.count)
      for (columnIndex, panel) in row.enumerated() {
        result[panel.id] = ChatPanelFrame(
          x: 0.5 + Double(columnIndex) * columnWidth,
          y: Double(rowIndex) * rowHeight,
          width: columnWidth,
          height: rowHeight
        )
      }
    }
    return result
  }

  public func neighbor(
    from panelID: ChatPanelID,
    direction: ChatPanelDirection
  ) -> ChatPanelID? {
    let frames = normalizedFrames()
    guard let source = frames[panelID] else { return nil }
    let order = Dictionary(uniqueKeysWithValues:
      panels.enumerated().map { ($0.element.id, $0.offset) }
    )
    let epsilon = 0.000_001

    let candidates = panels.compactMap { panel -> (
      id: ChatPanelID,
      gap: Double,
      perpendicularDistance: Double,
      order: Int
    )? in
      guard panel.id != panelID, let frame = frames[panel.id] else { return nil }
      let gap: Double
      let perpendicularDistance: Double
      switch direction {
      case .left:
        guard frame.maxX <= source.minX + epsilon else { return nil }
        gap = max(0, source.minX - frame.maxX)
        perpendicularDistance = abs(source.midY - frame.midY)
      case .right:
        guard frame.minX >= source.maxX - epsilon else { return nil }
        gap = max(0, frame.minX - source.maxX)
        perpendicularDistance = abs(source.midY - frame.midY)
      case .up:
        guard frame.maxY <= source.minY + epsilon else { return nil }
        gap = max(0, source.minY - frame.maxY)
        perpendicularDistance = abs(source.midX - frame.midX)
      case .down:
        guard frame.minY >= source.maxY - epsilon else { return nil }
        gap = max(0, frame.minY - source.maxY)
        perpendicularDistance = abs(source.midX - frame.midX)
      }
      return (panel.id, gap, perpendicularDistance, order[panel.id, default: 0])
    }

    return candidates.min {
      if abs($0.gap - $1.gap) > epsilon { return $0.gap < $1.gap }
      if abs($0.perpendicularDistance - $1.perpendicularDistance) > epsilon {
        return $0.perpendicularDistance < $1.perpendicularDistance
      }
      return $0.order < $1.order
    }?.id
  }

  private func auxiliaryLocation(
    of panelID: ChatPanelID
  ) -> (row: Int, column: Int)? {
    for (rowIndex, row) in auxiliaryRows.enumerated() {
      if let columnIndex = row.firstIndex(where: { $0.id == panelID }) {
        return (rowIndex, columnIndex)
      }
    }
    return nil
  }

  /// Puts the typing focus in a panel's composer, as opening a new chat does.
  public mutating func focusComposer(in panelID: ChatPanelID) {
    requestComposerFocus(for: panelID)
  }

  private mutating func requestComposerFocus(for panelID: ChatPanelID) {
    focusGeneration += 1
    focusRequest = ChatPanelFocusRequest(
      panelID: panelID,
      generation: focusGeneration
    )
  }
}
