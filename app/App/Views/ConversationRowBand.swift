import AppKit
import SwiftUI

/// Which of a chat's rows are drawn. The transcript lays its rows out eagerly
/// (see `CloudConversation`), and every drawn row costs every scroll frame:
/// SwiftUI updates it and AppKit walks its views. So only the rows within
/// about a window's height of what shows are drawn. Every other row already
/// drawn once stands in as empty space of the height it last had, each run
/// of them as one: the transcript keeps its height and the scroll view its
/// anchors, and SwiftUI keeps only a few views however long the chat.
///
/// A row is drawn anyway until it has been measured, and while its height
/// can change by itself or holds what the reader did in it: a running turn,
/// a visual reply, an attachment, opened work, a row the reader acted in, or
/// one about to be scrolled to. With VoiceOver on, every row is drawn.
@MainActor
@Observable
final class ConversationRowBand {
    /// What the transcript draws, in order: rows, and each run of rows
    /// standing in between them as one stretch of empty space.
    enum Piece<Row: Identifiable>: Identifiable where Row.ID == String {
        case row(Row)
        case standIn(id: String, height: CGFloat)

        var id: String {
            switch self {
            case .row(let row): row.id
            case .standIn(let id, _): id
            }
        }
    }

    /// The stretch whose rows are drawn, from the first drawn row's top.
    /// Nil until the transcript first reports what shows: every row is drawn.
    /// Changed between passes, it draws the rows again (`drawnChanges`).
    @ObservationIgnored private var drawn: ClosedRange<CGFloat>? {
        didSet { if !inPass, drawn != oldValue { drawnChanges &+= 1 } }
    }
    private var drawnChanges = 0
    /// A pass of the rows is under way: what it changes draws nothing again.
    @ObservationIgnored private var inPass = false
    /// The chat whose rows these are.
    @ObservationIgnored private var chatID: String?
    /// Counts passes asked for when what is drawn changes for another reason:
    /// first measurements, rows shrinking and a row asked for.
    private(set) var passes = 0
    /// VoiceOver is on: every row the chat holds is drawn, from the first.
    private(set) var drawsEveryRow = NSWorkspace.shared.isVoiceOverEnabled
    @ObservationIgnored private var heights: [String: CGFloat] = [:]
    @ObservationIgnored private var passQueued = false
    /// Rows drawn wherever they are: the reader acted in them (what they
    /// opened or chose there is the row's own), or they are scrolled to.
    @ObservationIgnored private var kept: Set<String> = []
    @ObservationIgnored private var interactions: [String: ConversationTranscriptInteraction] = [:]
    @ObservationIgnored private var visualReplies: [String: (records: Int, has: Bool)] = [:]
    /// The chat's own action for the reader acting in it.
    @ObservationIgnored var chatInteraction = ConversationTranscriptInteraction.none

    /// What shows, as last reported.
    @ObservationIgnored private var shown: ClosedRange<CGFloat>?
    @ObservationIgnored private var wideningQueued = false
    /// The rows in order, with the gap above each, as the last pass had them.
    @ObservationIgnored private var order: [(id: String, gap: CGFloat)] = []
    /// Rows in `order` not measured yet: until they are, where rows are is
    /// not known, and what is drawn stays as it is.
    @ObservationIgnored private var unmeasured: Set<String> = []
    /// Each row's top, in order, from the heights measured so far.
    @ObservationIgnored private var tops: [(id: String, top: CGFloat)] = []
    @ObservationIgnored private var topsByID: [String: CGFloat] = [:]
    @ObservationIgnored private var topsAreStale = false
    /// The row that showed at the top when `drawn` was set, and its top then:
    /// `drawn` moves with it, so rows laid out or measured above it (older
    /// rows paged in, a resize) never leave what shows standing in.
    @ObservationIgnored private var anchor: (id: String, top: CGFloat)?
    /// The rows drawn wherever they were in the last pass. One that no longer
    /// is (its turn ended) is drawn one pass more, so it stands in at the
    /// height of what it settled to, not of what it was.
    @ObservationIgnored private var drewAnyway: Set<String> = []
    @ObservationIgnored private var voiceOver: NSKeyValueObservation?

    init() {
        // VoiceOver coming on reaches the rows standing in at once, not at the next scroll.
        voiceOver = NSWorkspace.shared.observe(\.isVoiceOverEnabled) { [weak self] _, _ in
            Task { @MainActor [weak self] in self?.voiceOverChanged() }
        }
    }

    private func voiceOverChanged() {
        let on = NSWorkspace.shared.isVoiceOverEnabled
        if drawsEveryRow != on { drawsEveryRow = on }
        if on {
            drawn = nil
        } else if let shown {
            shows(shown)
        }
    }

    /// Past what shows, on each side, at least this much is drawn.
    private static let leastMargin: CGFloat = 800
    /// How far what shows moves before the drawn stretch follows it: each
    /// move draws a row or so more, not a window's worth.
    private static let step: CGFloat = 256

    /// What shows now, from the first drawn row's top.
    func shows(_ visible: ClosedRange<CGFloat>) {
        shown = visible
        // VoiceOver moves only between rows that are there: every row is.
        guard !NSWorkspace.shared.isVoiceOverEnabled else {
            drawn = nil
            return
        }
        guard unmeasured.isEmpty else { return }
        if topsAreStale { layOut() }
        let margin = Self.margin(around: visible)
        let now = drawn.map(moved)
        if let now, now.lowerBound <= visible.lowerBound - margin + Self.step,
           now.upperBound >= visible.upperBound + margin - Self.step { return }
        if let now, !now.overlaps(visible) {
            // A jump past everything drawn: what shows is drawn in this
            // frame, and what lies around it a turn later.
            draw(visible)
            widenLater()
        } else {
            draw((visible.lowerBound - margin)...(visible.upperBound + margin))
        }
    }

    /// Draws `stretch`, anchored to the row showing at the top.
    private func draw(_ stretch: ClosedRange<CGFloat>) {
        if let shown {
            // The last row whose top is at or above what shows.
            var low = 0, high = tops.count
            while low < high {
                let middle = (low + high) / 2
                if tops[middle].top <= shown.lowerBound { low = middle + 1 } else { high = middle }
            }
            anchor = low > 0 ? tops[low - 1] : tops.first
        }
        drawn = stretch
    }

    /// `stretch` where its anchor row is now.
    private func moved(_ stretch: ClosedRange<CGFloat>) -> ClosedRange<CGFloat> {
        guard let anchor, let top = topsByID[anchor.id], top != anchor.top else { return stretch }
        return (stretch.lowerBound + top - anchor.top)...(stretch.upperBound + top - anchor.top)
    }

    private static func margin(around visible: ClosedRange<CGFloat>) -> CGFloat {
        max(visible.upperBound - visible.lowerBound, leastMargin)
    }

    /// Draws around what shows once this frame is committed: a run loop
    /// timer fires only after the run loop has drawn, where work queued for
    /// the main actor can still run before it.
    private func widenLater() {
        guard !wideningQueued else { return }
        wideningQueued = true
        let timer = Timer(timeInterval: 0, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.widen() }
        }
        RunLoop.main.add(timer, forMode: .common)
    }

    private func widen() {
        wideningQueued = false
        guard !NSWorkspace.shared.isVoiceOverEnabled, let shown, unmeasured.isEmpty else { return }
        if topsAreStale { layOut() }
        let margin = Self.margin(around: shown)
        draw((shown.lowerBound - margin)...(shown.upperBound + margin))
    }

    /// A drawn row's height, without the gap above it.
    func measured(_ rowID: String, height: CGFloat) {
        let previous = heights[rowID]
        guard previous != height else { return }
        heights[rowID] = height
        topsAreStale = true
        if let previous {
            // Folding work can pull rows that stood in below it into view
            // without moving the viewport. Rebuild from the new heights even
            // if no scroll or message arrives. Streaming growth needs no pass.
            if height < previous, drawn != nil { passLater() }
            return
        }
        if drawn != nil { passLater() }
        // The last row laid out without its height has it: what showed
        // meanwhile is placed now.
        if unmeasured.remove(rowID) != nil, unmeasured.isEmpty, let shown { shows(shown) }
    }

    /// Draws a row wherever it is, from the next pass on: one about to be scrolled to.
    func keep(_ rowID: String) {
        guard kept.insert(rowID).inserted else { return }
        passLater()
    }

    /// One pass for everything asked of it until then.
    private func passLater() {
        guard !passQueued else { return }
        passQueued = true
        Task { @MainActor [weak self] in
            guard let self else { return }
            passQueued = false
            passes &+= 1
        }
    }

    /// Another chat: nothing it measured holds for it. The first pass of the
    /// chat's rows has usually done this already, so they are drawn once.
    func reset(for chatID: String?) {
        guard chatID != self.chatID else { return }
        forget(for: chatID)
    }

    private func forget(for chatID: String?) {
        self.chatID = chatID
        drawn = nil
        shown = nil
        anchor = nil
        order = []
        unmeasured = []
        tops = []
        topsByID = [:]
        topsAreStale = false
        heights = [:]
        kept = []
        drewAnyway = []
        interactions = [:]
        visualReplies = [:]
    }

    /// What to draw of `rows`: each row, or its stretch of rows standing in.
    /// `gap` gives each row's gap above it, which a drawn row keeps itself;
    /// `drawsAnyway` the rows drawn wherever they are.
    func pieces<Row: Identifiable>(_ rows: [Row], of chatID: String, gap: (Row) -> CGFloat,
                                   drawsAnyway: (Row) -> Bool) -> [Piece<Row>] where Row.ID == String {
        _ = drawnChanges
        if chatID != self.chatID {
            inPass = true
            forget(for: chatID)
            inPass = false
        }
        order = rows.enumerated().map { index, row in (row.id, index > 0 ? gap(row) : 0) }
        unmeasured = Set(rows.lazy.map(\.id).filter { self.heights[$0] == nil })
        layOut()
        var anyway = Set<String>()
        for row in rows where kept.contains(row.id) || drawsAnyway(row) { anyway.insert(row.id) }
        let settling = drewAnyway.subtracting(anyway)
        drewAnyway = anyway
        guard let drawn = drawn.map(moved) else { return rows.map { .row($0) } }
        var pieces: [Piece<Row>] = []
        /// The height of the rows standing in since the last one drawn.
        var standing: CGFloat?
        for (index, row) in rows.enumerated() {
            let rowGap = order[index].gap
            // Not measured yet: drawn, and measured in its first layout.
            if let height = heights[row.id] {
                let rowTop = tops[index].top
                if rowTop + height < drawn.lowerBound || rowTop > drawn.upperBound,
                   !anyway.contains(row.id), !settling.contains(row.id) {
                    standing = (standing ?? 0) + rowGap + height
                    continue
                }
            }
            if let height = standing {
                pieces.append(.standIn(id: "above:\(row.id)", height: height))
                standing = nil
            }
            pieces.append(.row(row))
        }
        if let standing { pieces.append(.standIn(id: "end", height: standing)) }
        return pieces
    }

    /// Each row's top in the last pass, in order; none until every row is measured.
    var rowTops: [CGFloat] {
        guard unmeasured.isEmpty else { return [] }
        if topsAreStale { layOut() }
        return tops.map(\.top)
    }

    /// Each row's top from the heights measured so far; one not measured yet takes none.
    private func layOut() {
        var tops: [(id: String, top: CGFloat)] = []
        tops.reserveCapacity(order.count)
        var top: CGFloat = 0
        for row in order {
            top += row.gap
            tops.append((row.id, top))
            top += heights[row.id] ?? 0
        }
        self.tops = tops
        topsByID = Dictionary(tops.map { ($0.id, $0.top) }, uniquingKeysWith: { first, _ in first })
        topsAreStale = false
    }

    /// Whether a run's work holds a visual reply, which loads its page and
    /// its height when it is drawn; worked out again when its work grows.
    func hasVisualReply(_ runID: String, in records: [WorkspaceRunActivityRecord]) -> Bool {
        if let known = visualReplies[runID], known.records == records.count { return known.has }
        let has = records.contains { $0.activity.htmlRender != nil }
        visualReplies[runID] = (records.count, has)
        return has
    }

    /// The reader's action in one row: the row is drawn from then on, and
    /// the chat's own action follows. The same value for the row each pass.
    func interaction(in rowID: String) -> ConversationTranscriptInteraction {
        if let interaction = interactions[rowID] { return interaction }
        let interaction = ConversationTranscriptInteraction(owner: RowOwner()) { [weak self] in
            guard let self else { return }
            kept.insert(rowID)
            chatInteraction()
        }
        interactions[rowID] = interaction
        return interaction
    }

    private final class RowOwner: Sendable {}
}
