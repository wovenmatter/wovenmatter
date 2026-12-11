import AppKit
import SwiftUI

/// Something the person can drag to a new place. A drop makes the same move as
/// the item's Move up, Move down or Move to menu.
enum MovableItem: Hashable, Sendable {
    /// A note or app.
    case note(String)
    /// A chat, or a bot chat in the Inbox, by its session.
    case conversation(String)
    case project(String)
    case botGroup(String)
    case bot(String)
}

/// Where a drop lands on the row under the pointer.
enum DropPlacement: Sendable {
    case before
    case into
    case after
}

/// The places a target offers for one dragged item.
enum DropZones: Sendable {
    /// Above or below the target, for reordering.
    case reorder
    /// Onto the target, for moving into it.
    case into
    /// Above, onto, or below: the middle half moves into it.
    case reorderOrInto

    func placement(at y: CGFloat, height: CGFloat) -> DropPlacement {
        let fraction = height > 0 ? y / height : 0.5
        switch self {
        case .reorder: return fraction < 0.5 ? .before : .after
        case .into: return .into
        case .reorderOrInto: return fraction < 0.25 ? .before : fraction > 0.75 ? .after : .into
        }
    }
}

/// The move a drop makes. A reorder shows the new order before it returns, so the
/// row lands where the gap was; the task, when there is one, is the save it started.
typealias DropAction = @MainActor () -> Task<Void, Never>?

/// What a row does with an item dropped on it.
struct DropTarget {
    var cornerRadius: CGFloat = 8
    /// The places it offers the item, or nil when it takes none.
    let zones: @MainActor (MovableItem) -> DropZones?
    /// The move for a placement; nil where the drop would change nothing.
    let resolve: @MainActor (MovableItem, DropPlacement) -> DropAction?
}

extension Array where Element: Equatable {
    /// The list after moving `element` to the other side of `target`'s place, or nil
    /// when either is missing or nothing would change.
    func moving(_ element: Element, to target: Element, _ placement: DropPlacement) -> [Element]? {
        guard element != target, contains(element), contains(target), placement != .into else { return nil }
        var result = self
        result.removeAll { $0 == element }
        guard let index = result.firstIndex(of: target) else { return nil }
        result.insert(element, at: placement == .before ? index : index + 1)
        return result == self ? nil : result
    }
}

/// One of the pinned rows `ids`, in the order shown: another of them dragged onto it takes
/// a neighbour's place, as Move up and Move down do, and `move` gets its id and the neighbour's.
@MainActor
func pinnedDropTarget(_ id: String, in ids: [String], as item: @escaping (String) -> MovableItem,
                      move: @escaping @MainActor (String, String) -> Void) -> DropTarget {
    func pinned(_ dropped: MovableItem) -> String? { ids.first { item($0) == dropped && $0 != id } }
    return DropTarget { dropped in pinned(dropped) == nil ? nil : .reorder } resolve: { dropped, placement in
        guard let moving = pinned(dropped),
              let neighbor = PinnedOrder.neighbor(moving: moving, to: id, placement, in: ids) else { return nil }
        return { move(moving, neighbor); return nil }
    }
}

extension Notification.Name {
    /// A row was lifted to be dragged: hover cards close.
    static let sidebarDragBegan = Notification.Name("WovenSidebarDragBegan")
}

extension EnvironmentValues {
    @Entry var sidebarDrag: SidebarDragController? = nil
    /// The rail a row is in: a drag that leaves it and lands nowhere puts the item back.
    @Entry var sidebarDragRail = ""
    /// The row is lifted for a drag, so it is drawn as it was before it was pressed.
    @Entry var isDragLifted = false
    /// The container a handle picks up.
    @Entry fileprivate var dragContainerRow: DragRow? = nil
}

extension View {
    /// Lets the person drag this row to move `item`, when `draggable`, and drop items on it as `target` says.
    func movable(_ item: MovableItem, target: DropTarget? = nil, draggable: Bool = true) -> some View {
        modifier(DragHandle(item: item, enabled: draggable)).modifier(DragContainer(item: item, target: target))
    }

    /// What moves when `item`'s handle is dragged: this view and everything in it.
    func dragContainer(_ item: MovableItem, target: DropTarget? = nil) -> some View {
        modifier(DragContainer(item: item, target: target))
    }

    /// Where `item` is picked up; what moves is the `dragContainer` around it.
    func dragHandle(_ item: MovableItem) -> some View {
        modifier(DragHandle(item: item))
    }

    /// Takes dragged items as `target` says, without being draggable itself.
    func dropTarget(_ target: DropTarget) -> some View {
        modifier(DragContainer(item: nil, target: target))
    }

    /// Held under a drag for a moment, runs `action`: a back button opens the page behind.
    func dragSpringLoaded(_ action: (() -> Void)?) -> some View {
        modifier(DragSpring(action: action))
    }

    /// One sidebar rail, whose rows a drag moves among.
    func sidebarDragRail(_ id: String) -> some View {
        modifier(DragRail(id: id))
    }

    /// The window's drags: every rail below shares them, and the lifted row is drawn over everything.
    func sidebarDragLayer() -> some View {
        modifier(DragLayer())
    }
}

// MARK: Rows

/// A row's frames in window coordinates: all of it, and the part its scroll view shows.
struct DragFrames: Equatable {
    var full: CGRect = .null
    var visible: CGRect = .null

    init() {}

    init(_ proxy: GeometryProxy) {
        full = proxy.frame(in: .global)
        var local = CGRect(origin: .zero, size: proxy.size)
        if let scroll = proxy.bounds(of: .scrollView) { local = local.intersection(scroll) }
        visible = local.isNull || local.isEmpty ? .null : local.offsetBy(dx: full.minX, dy: full.minY)
    }
}

/// One draggable row or drop target, and how a drag shows on it.
@MainActor
@Observable
final class DragRow {
    /// Lifted out: drawn as nothing, and taking no room while its gap is elsewhere.
    var hidden = false
    var collapsed = false
    /// Room opened above or below it, where the dragged row would land.
    var gapBefore: CGFloat = 0
    var gapAfter: CGFloat = 0
    var highlighted = false

    @ObservationIgnored var item: MovableItem?
    @ObservationIgnored var target: DropTarget?
    @ObservationIgnored var rail = ""
    @ObservationIgnored var frames = DragFrames()
    /// Where its handle is, when the handle is only part of it, as a team lead heads its team.
    @ObservationIgnored var handle: CGRect = .null
}

private struct DragContainer: ViewModifier {
    @Environment(\.sidebarDrag) private var controller
    @Environment(\.sidebarDragRail) private var rail
    @Environment(\.wovenTheme) private var theme
    let item: MovableItem?
    let target: DropTarget?
    @State private var row = DragRow()

    func body(content: Content) -> some View {
        // Kept current for the drag to read; not observed.
        row.item = item
        row.target = target
        row.rail = rail
        return content
            .environment(\.dragContainerRow, row)
            .overlay {
                if row.highlighted {
                    RoundedRectangle(cornerRadius: target?.cornerRadius ?? 8, style: .continuous)
                        .fill(theme.palette.themeSoft)
                        .allowsHitTesting(false)
                        .transition(.opacity)
                }
            }
            // Hidden whenever collapsed, so what overflows the closed frame never shows.
            .frame(height: row.collapsed ? 0 : nil, alignment: .top)
            .opacity(row.hidden ? 0 : 1)
            .onGeometryChange(for: DragFrames.self, of: { DragFrames($0) }, action: { row.frames = $0 })
            .padding(.top, row.gapBefore)
            .padding(.bottom, row.gapAfter)
            .onAppear { controller?.register(row) }
            .onDisappear { controller?.unregister(row) }
    }
}

private struct DragHandle: ViewModifier {
    @Environment(\.sidebarDrag) private var controller
    @Environment(\.sidebarDragRail) private var rail
    @Environment(\.dragContainerRow) private var container
    let item: MovableItem
    var enabled = true
    @State private var lifted = false

    func body(content: Content) -> some View {
        content
            .environment(\.isDragLifted, lifted)
            .onGeometryChange(for: CGRect.self, of: { $0.frame(in: .global) }, action: { container?.handle = $0 })
            .simultaneousGesture(
                DragGesture(minimumDistance: 4, coordinateSpace: .global)
                    .onChanged { value in
                        controller?.drag(item, rail: rail, value: value) { lifted = $0 }
                    }
                    .onEnded { _ in controller?.release() },
                including: enabled ? .all : .subviews
            )
    }
}

/// A place that runs its action while a drag rests on it.
@MainActor
final class DragSpringTarget {
    var action: (() -> Void)?
    var frame: CGRect = .null
}

private struct DragSpring: ViewModifier {
    @Environment(\.sidebarDrag) private var controller
    let action: (() -> Void)?
    @State private var spring = DragSpringTarget()

    func body(content: Content) -> some View {
        spring.action = action
        return content
            .onGeometryChange(for: CGRect.self, of: { $0.frame(in: .global) }, action: { spring.frame = $0 })
            .onAppear { controller?.register(spring) }
            .onDisappear { controller?.unregister(spring) }
    }
}

private struct DragRail: ViewModifier {
    @Environment(\.sidebarDrag) private var controller
    let id: String
    /// This page of the rail: the page going and the page coming each hold a place in it.
    @State private var page = UUID()

    func body(content: Content) -> some View {
        content
            .environment(\.sidebarDragRail, id)
            .onGeometryChange(for: CGRect.self, of: { $0.frame(in: .global) }, action: { controller?.setRail(id, page: page, frame: $0) })
            .onDisappear { controller?.setRail(id, page: page, frame: nil) }
    }
}

private struct DragLayer: ViewModifier {
    @State private var controller = SidebarDragController()

    func body(content: Content) -> some View {
        content
            .environment(\.sidebarDrag, controller)
            .overlay(alignment: .topLeading) { DragLiftView(controller: controller) }
    }
}

/// The lifted row, following the pointer.
private struct DragLiftView: View {
    @Environment(\.wovenTheme) private var theme
    let controller: SidebarDragController
    @State private var origin = CGPoint.zero

    var body: some View {
        ZStack(alignment: .topLeading) {
            if let lift = controller.lift {
                let shape = RoundedRectangle(cornerRadius: 9, style: .continuous)
                Image(nsImage: lift.image)
                    .resizable()
                    .frame(width: lift.size.width, height: lift.size.height)
                    .background(theme.palette.railReducedFill, in: shape)
                    .clipShape(shape)
                    .overlay { shape.strokeBorder(theme.palette.border, lineWidth: 0.5).opacity(lift.raised ? 1 : 0) }
                    .shadow(color: .black.opacity(lift.raised ? 0.18 : 0), radius: lift.raised ? 14 : 0, y: lift.raised ? 6 : 0)
                    .scaleEffect(lift.scale, anchor: .topLeading)
                    .opacity(lift.opacity)
                    // Two offsets, so the pointer's moves never cut short the tuck's animation.
                    .offset(x: -lift.grab.dx, y: -lift.grab.dy)
                    .offset(x: lift.pointer.x - origin.x, y: lift.pointer.y - origin.y)
                    .id(lift.id)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .onGeometryChange(for: CGPoint.self, of: { $0.frame(in: .global).origin }, action: { origin = $0 })
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

// MARK: Drag

/// A window's drags in its sidebars. The row under the pointer is found from the frames
/// rows report, the lifted row is a picture of it drawn over the window, and the rows
/// part where it would land. The pointer is followed from the window's own events once
/// the drag starts, so the drag lives on when the page it started on goes.
@MainActor
@Observable
final class SidebarDragController {
    struct Lift {
        let id = UUID()
        var image: NSImage
        var size: CGSize
        /// Where the pointer holds it, in window coordinates: moved without animation.
        var pointer: CGPoint
        /// From its top left to the pointer: animated, as it tucks under the pointer and back.
        var grab: CGVector
        var scale: CGFloat = 1
        var opacity: Double = 1
        var raised = false

        var origin: CGPoint { CGPoint(x: pointer.x - grab.dx, y: pointer.y - grab.dy) }
    }

    /// The only property views observe besides each row's own: the lifted row.
    private(set) var lift: Lift?

    private struct Gap {
        let row: DragRow
        let placement: DropPlacement
        let action: DropAction
    }

    private struct Into {
        let row: DragRow
        let action: DropAction
    }

    private enum Phase { case lifting, dragging, landing }

    private struct Session {
        let item: MovableItem
        let source: DragRow
        let rail: String
        weak var window: NSWindow?
        /// Added to a point in the window's content view, measured from its top left,
        /// it gives SwiftUI's global point.
        let offset: CGVector
        let start: CGPoint
        let began = CACurrentMediaTime()
        var pointer: CGPoint
        let height: CGFloat
        /// Rows inside the lifted one, which are never targets.
        let carried: Set<ObjectIdentifier>
        var grab = CGVector.zero
        /// Small and under the pointer, so the row it would drop into shows.
        var tucked = false
        var phase = Phase.lifting
        var gap: Gap?
        var into: Into?
        let setLifted: (Bool) -> Void
        var spring: (target: DragSpringTarget, since: CFTimeInterval, fired: Bool)?
    }

    @ObservationIgnored private var rows: [ObjectIdentifier: DragRow] = [:]
    @ObservationIgnored private var springs: [ObjectIdentifier: DragSpringTarget] = [:]
    @ObservationIgnored private var rails: [String: [UUID: CGRect]] = [:]
    @ObservationIgnored private var session: Session?
    /// The end of the landing under way, which a new drag runs at once.
    @ObservationIgnored private var landed: (() -> Void)?
    @ObservationIgnored private var monitor: Any?
    @ObservationIgnored private var ticker: DragTicker?
    @ObservationIgnored private var scrollViews: [NSScrollView] = []

    private static let parting = Animation.smooth(duration: 0.24)

    init() {
        #if DEBUG
        Self.debugCurrent = self
        #endif
    }

    // MARK: Registration

    func register(_ row: DragRow) { rows[ObjectIdentifier(row)] = row }

    func unregister(_ row: DragRow) {
        rows[ObjectIdentifier(row)] = nil
        guard let session, session.phase == .dragging else { return }
        if row === session.source { note("the lifted row left the list") }
        if session.into?.row === row { apply(gap: session.gap, into: nil) }
        if session.gap?.row === row { apply(gap: nil, into: self.session?.into) }
    }

    func register(_ spring: DragSpringTarget) { springs[ObjectIdentifier(spring)] = spring }
    func unregister(_ spring: DragSpringTarget) { springs[ObjectIdentifier(spring)] = nil }

    func setRail(_ id: String, page: UUID, frame: CGRect?) { rails[id, default: [:]][page] = frame }

    private func rail(_ id: String, contains point: CGPoint) -> Bool {
        rails[id]?.values.contains { $0.contains(point) } ?? false
    }

    private func isRegistered(_ row: DragRow) -> Bool { rows[ObjectIdentifier(row)] === row }

    // MARK: Following the pointer

    /// From the handle's gesture: starts a drag, or follows one the window's events don't reach.
    func drag(_ item: MovableItem, rail: String, value: DragGesture.Value, setLifted: @escaping (Bool) -> Void) {
        // The last drop is still landing: it lands now, so this drag can begin.
        if session?.phase == .landing { landed?() }
        guard session == nil else {
            if let session, session.item != item { note("ignored \(item): \(session.item) is \(session.phase)") }
            return
        }
        guard lift == nil, !NSEvent.modifierFlags.contains(.control),
              let event = NSApp.currentEvent, let window = event.window, let content = window.contentView,
              let source = container(of: item, rail: rail, at: value.startLocation)
        else {
            note("no lift for \(item) in \(rail) at \(value.startLocation): lift \(lift != nil), event \(NSApp.currentEvent?.type.rawValue ?? 0), window \(NSApp.currentEvent?.window != nil)")
            return
        }
        note("lift \(item) in \(rail) at \(value.startLocation)")
        let point = Self.topLeft(event.locationInWindow, in: content)
        let offset = CGVector(dx: value.location.x - point.x, dy: value.location.y - point.y)
        let home = source.frames.full
        var carried = Set<ObjectIdentifier>()
        for (id, row) in rows where row !== source && home.contains(row.frames.full) { carried.insert(id) }
        session = Session(item: item, source: source, rail: rail, window: window, offset: offset,
                          start: value.startLocation, pointer: value.location, height: home.height,
                          carried: carried, setLifted: setLifted)
        setLifted(true)
        NotificationCenter.default.post(name: .sidebarDragBegan, object: nil)
        startFollowing(window)
        // Drawn unpressed first, then pictured.
        DispatchQueue.main.async { DispatchQueue.main.async { self.raise() } }
    }

    private func container(of item: MovableItem, rail: String, at point: CGPoint) -> DragRow? {
        rows.values
            .filter { $0.item == item && $0.rail == rail && $0.frames.full.insetBy(dx: -1, dy: -1).contains(point) }
            .min { $0.frames.full.height < $1.frames.full.height }
    }

    private func raise() {
        guard let session, session.phase == .lifting else { return }
        let source = session.source
        let frame = source.frames.visible.isNull ? source.frames.full : source.frames.visible
        guard isRegistered(source), !frame.isEmpty, let window = session.window,
              let image = picture(of: frame, in: window, offset: session.offset)
        else {
            note("no picture: registered \(isRegistered(source)), frame \(frame)")
            return cancel(animated: false)
        }
        let grab = CGVector(dx: session.start.x - frame.minX, dy: session.start.y - frame.minY)
        withTransaction(Transaction(animation: nil)) {
            lift = Lift(image: image, size: frame.size, pointer: session.start, grab: grab)
            source.hidden = true
        }
        self.session?.phase = .dragging
        self.session?.grab = grab
        withAnimation(.smooth(duration: 0.16)) {
            lift?.scale = 1.02
            lift?.raised = true
            lift?.pointer = session.pointer
        }
        retarget()
    }

    private func startFollowing(_ window: NSWindow) {
        scrollViews = Self.scrollViews(in: window.contentView)
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDragged, .leftMouseUp, .keyDown]) { [weak self] event in
            self?.handle(event) ?? event
        }
        ticker = DragTicker(view: window.contentView) { [weak self] interval in self?.tick(interval) }
    }

    private func handle(_ event: NSEvent) -> NSEvent? {
        guard let session, event.window === session.window || event.type == .keyDown else { return event }
        switch event.type {
        case .leftMouseDragged:
            if let content = event.window?.contentView {
                let point = Self.topLeft(event.locationInWindow, in: content)
                move(to: CGPoint(x: point.x + session.offset.dx, y: point.y + session.offset.dy))
            }
            return nil
        case .leftMouseUp:
            let click = isClick(session)
            release()
            if click { return event }
            // Let go far away, so the row's button takes no click.
            return NSEvent.mouseEvent(
                with: .leftMouseUp, location: NSPoint(x: -10_000, y: -10_000), modifierFlags: event.modifierFlags,
                timestamp: event.timestamp, windowNumber: event.windowNumber, context: nil,
                eventNumber: event.eventNumber, clickCount: event.clickCount, pressure: 0) ?? event
        case .keyDown where event.keyCode == 53:
            cancel(animated: true)
            return nil
        default:
            return event
        }
    }

    private func stopFollowing() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        ticker?.stop()
        ticker = nil
        scrollViews = []
    }

    private func move(to point: CGPoint) {
        guard let session else { return }
        self.session?.pointer = point
        #if DEBUG
        debugMoves += 1
        #endif
        guard session.phase == .dragging else { return }
        var transaction = Transaction(animation: nil)
        transaction.disablesAnimations = true
        withTransaction(transaction) { lift?.pointer = point }
        retarget()
    }

    // MARK: Where it would land

    private func retarget() {
        guard let session, session.phase == .dragging else { return }
        let point = session.pointer
        let item = session.item
        let candidate = rows.values
            .filter { row in
                row !== session.source && row.target != nil && !row.collapsed && !row.hidden
                    && !session.carried.contains(ObjectIdentifier(row)) && row.frames.visible.contains(point)
            }
            .compactMap { row in row.target?.zones(item).map { (row, $0) } }
            .min { $0.0.frames.full.width * $0.0.frames.full.height < $1.0.frames.full.width * $1.0.frames.full.height }

        var gap = session.gap
        var into: Into?
        if let (row, zones) = candidate, let target = row.target {
            let placement = Self.placement(zones, at: point, on: row)
            let action = target.resolve(item, placement)
            switch placement {
            case .before, .after:
                gap = action.map { Gap(row: row, placement: placement, action: $0) }
            case .into:
                into = action.map { Into(row: row, action: $0) }
            }
        } else if let current = gap, gapFrame(current, height: session.height).contains(point) {
            // Over the open gap: it stays.
        } else if !rail(session.rail, contains: point) {
            gap = nil
        }
        apply(gap: gap, into: into)
    }

    /// Above, onto or below `row`. Onto a team lead is onto its own row, not its team,
    /// and the rest of its row is above the team: below the row are the members.
    private static func placement(_ zones: DropZones, at point: CGPoint, on row: DragRow) -> DropPlacement {
        let frame = row.frames.full
        let head = row.handle
        guard zones == .reorderOrInto, !head.isNull, head.height < frame.height - 1, head.contains(point) else {
            return zones.placement(at: point.y - frame.minY, height: frame.height)
        }
        return zones.placement(at: point.y - head.minY, height: head.height) == .before ? .before : .into
    }

    private func gapFrame(_ gap: Gap, height: CGFloat) -> CGRect {
        let frame = gap.row.frames.full
        let y = gap.placement == .before ? frame.minY - height : frame.maxY
        return CGRect(x: frame.minX, y: y, width: frame.width, height: height)
    }

    private func apply(gap: Gap?, into: Into?) {
        guard let session else { return }
        let gapChanged = session.gap?.row !== gap?.row || session.gap?.placement != gap?.placement
        let intoChanged = session.into?.row !== into?.row
        self.session?.gap = gap
        self.session?.into = into
        let tucked = into != nil || !rail(session.rail, contains: session.pointer)
        if tucked != session.tucked {
            self.session?.tucked = tucked
            withAnimation(.smooth(duration: 0.2)) {
                lift?.grab = tucked ? CGVector(dx: -14, dy: -10) : session.grab
                lift?.scale = tucked ? 0.8 : 1.02
            }
        }
        guard gapChanged || intoChanged else { return }
        note("over \(gap.map { "\($0.placement) \(String(describing: $0.row.item))" } ?? "no gap"), into \(into.map { String(describing: $0.row.item) } ?? "none")")
        withAnimation(Self.parting) {
            if gapChanged {
                if let old = session.gap?.row {
                    old.gapBefore = 0
                    old.gapAfter = 0
                }
                if let gap {
                    if gap.placement == .before { gap.row.gapBefore = session.height } else { gap.row.gapAfter = session.height }
                }
                session.source.collapsed = gap != nil
            }
            if intoChanged {
                session.into?.row.highlighted = false
                into?.row.highlighted = true
            }
        }
    }

    // MARK: Letting go

    func release() {
        guard let session else { return }
        note("release \(session.phase) at \(session.pointer): gap \(session.gap.map { "\($0.placement) \(String(describing: $0.row.item))" } ?? "none"), into \(session.into.map { String(describing: $0.row.item) } ?? "none"), in rail \(rail(session.rail, contains: session.pointer))")
        switch session.phase {
        case .lifting: cancel(animated: false)
        case .landing: break
        case .dragging:
            if let into = session.into { land(into: into) }
            else if let gap = session.gap { land(in: gap) }
            else { cancel(animated: !isClick(session)) }
        }
    }

    /// Let go where it was picked up, a moment after: a click that wobbled, which the row takes.
    private func isClick(_ session: Session) -> Bool {
        guard session.phase != .landing, session.gap == nil, session.into == nil else { return false }
        return session.phase == .lifting || (CACurrentMediaTime() - session.began < 0.3
            && hypot(session.pointer.x - session.start.x, session.pointer.y - session.start.y) < 8)
    }

    /// Into the gap, then the move, which shows the row there as the gap closes in the same instant.
    private func land(in gap: Gap) {
        guard let session else { return }
        self.session?.phase = .landing
        stopFollowing()
        let frame = gapFrame(gap, height: session.height)
        let done = whenLanded {
            var transaction = Transaction(animation: nil)
            transaction.disablesAnimations = true
            withTransaction(transaction) {
                _ = gap.action()
                self.reset()
            }
            #if DEBUG
            self.debugCheckLanding(session.item, rail: gap.row.rail, at: frame)
            #endif
            self.finish()
        }
        withAnimation(.spring(duration: 0.28, bounce: 0.12), completionCriteria: .logicallyComplete) {
            lift?.pointer = frame.origin
            lift?.grab = .zero
            lift?.scale = 1
            lift?.raised = false
        } completion: { done() }
    }

    /// Runs `body` once: when the landing's animation completes, or sooner when a new drag begins.
    private func whenLanded(_ body: @escaping () -> Void) -> () -> Void {
        var ran = false
        let once = {
            guard !ran else { return }
            ran = true
            self.landed = nil
            body()
        }
        landed = once
        return once
    }

    /// Into the row it was dropped on, which takes it as the gap closes.
    private func land(into: Into) {
        guard let session else { return }
        self.session?.phase = .landing
        stopFollowing()
        let source = session.source
        var task: Task<Void, Never>?
        withAnimation(Self.parting) {
            clearGap()
            task = into.action()
        }
        let target = into.row.frames.full
        let done = whenLanded {
            withAnimation(.smooth(duration: 0.2)) { into.row.highlighted = false }
            withTransaction(Transaction(animation: nil)) { self.lift = nil }
            self.finish()
            // Shown again if it is still listed here once the move is saved.
            Task { @MainActor in
                await task?.value
                withAnimation(.smooth(duration: 0.2)) { source.hidden = false }
            }
        }
        withAnimation(.easeIn(duration: 0.2), completionCriteria: .logicallyComplete) {
            lift?.pointer = CGPoint(x: target.midX, y: target.midY)
            lift?.grab = .zero
            lift?.scale = 0.3
            lift?.opacity = 0
        } completion: { done() }
    }

    /// Back where it came from.
    func cancel(animated: Bool) {
        note("cancel, animated \(animated)")
        guard let session else { return }
        stopFollowing()
        let source = session.source
        guard animated, session.phase == .dragging, lift != nil else {
            withTransaction(Transaction(animation: nil)) { reset() }
            return finish()
        }
        self.session?.phase = .landing
        var home = source.frames.full
        if let gap = session.gap, gap.row.rail == source.rail, gap.row.frames.full.minY < home.minY {
            home.origin.y -= session.height
        }
        withAnimation(Self.parting) {
            clearGap()
            session.into?.row.highlighted = false
        }
        let returns = isRegistered(source)
        let done = whenLanded {
            withTransaction(Transaction(animation: nil)) { self.reset() }
            #if DEBUG
            if returns { self.debugCheckLanding(session.item, rail: source.rail, at: home) }
            #endif
            self.finish()
        }
        withAnimation(.spring(duration: 0.3, bounce: 0.1), completionCriteria: .logicallyComplete) {
            if returns {
                lift?.pointer = home.origin
                lift?.grab = .zero
                lift?.scale = 1
                lift?.raised = false
            } else {
                lift?.scale = 0.6
                lift?.opacity = 0
            }
        } completion: { done() }
    }

    private func clearGap() {
        guard let session else { return }
        if let row = session.gap?.row {
            row.gapBefore = 0
            row.gapAfter = 0
        }
        session.source.collapsed = false
        self.session?.gap = nil
    }

    private func reset() {
        guard let session else { return }
        clearGap()
        session.into?.row.highlighted = false
        session.source.hidden = false
        lift = nil
    }

    private func finish() {
        stopFollowing()
        session?.setLifted(false)
        session = nil
    }

    // MARK: Each frame

    private func tick(_ interval: CFTimeInterval) {
        #if DEBUG
        if interval > 0 { debugIntervals.append(interval) }
        #endif
        guard let session, session.phase == .dragging else { return }
        autoscroll(at: session.pointer)
        springLoad(at: session.pointer)
        // Rows move under a still pointer as the list scrolls.
        retarget()
    }

    private func autoscroll(at point: CGPoint) {
        guard let session, let window = session.window, let content = window.contentView else { return }
        let edge: CGFloat = 36
        let hits = scrollViews.compactMap { scrollView -> (NSScrollView, CGRect)? in
            guard !scrollView.isHiddenOrHasHiddenAncestor, scrollView.window === window else { return nil }
            let frame = Self.globalFrame(of: scrollView, in: content, offset: session.offset)
            return frame.contains(point) ? (scrollView, frame) : nil
        }
        guard let (scrollView, frame) = hits.min(by: { $0.1.height < $1.1.height }) else { return }
        let fromTop = point.y - frame.minY
        let fromBottom = frame.maxY - point.y
        let distance = min(fromTop, fromBottom)
        guard distance < edge else { return }
        let speed = 2 + 14 * (1 - max(0, distance) / edge)
        let delta = fromTop < fromBottom ? -speed : speed
        let clip = scrollView.contentView
        var origin = clip.bounds.origin
        origin.y += clip.isFlipped ? delta : -delta
        let constrained = clip.constrainBoundsRect(NSRect(origin: origin, size: clip.bounds.size)).origin
        guard constrained != clip.bounds.origin else { return }
        clip.scroll(to: constrained)
        scrollView.reflectScrolledClipView(clip)
    }

    private func springLoad(at point: CGPoint) {
        guard let session else { return }
        guard let under = springs.values.first(where: { $0.action != nil && $0.frame.contains(point) }) else {
            self.session?.spring = nil
            return
        }
        let now = CACurrentMediaTime()
        guard let current = session.spring, current.target === under else {
            self.session?.spring = (under, now, false)
            return
        }
        if !current.fired, now - current.since > 0.5 {
            self.session?.spring?.fired = true
            withAnimation(.smooth(duration: 0.25)) { under.action?() }
        }
    }

    // MARK: Window geometry

    /// A point in the window's content view, measured from its top left.
    private static func topLeft(_ point: NSPoint, in content: NSView) -> CGPoint {
        let local = content.convert(point, from: nil)
        return CGPoint(x: local.x, y: content.isFlipped ? local.y : content.bounds.height - local.y)
    }

    private static func globalFrame(of view: NSView, in content: NSView, offset: CGVector) -> CGRect {
        let rect = content.convert(view.bounds, from: view)
        let y = content.isFlipped ? rect.minY : content.bounds.height - rect.maxY
        return CGRect(x: rect.minX + offset.dx, y: y + offset.dy, width: rect.width, height: rect.height)
    }

    private func picture(of frame: CGRect, in window: NSWindow, offset: CGVector) -> NSImage? {
        guard let content = window.contentView else { return nil }
        let top = frame.minY - offset.dy
        let y = content.isFlipped ? top : content.bounds.height - top - frame.height
        let rect = CGRect(x: frame.minX - offset.dx, y: y, width: frame.width, height: frame.height)
        guard let bitmap = content.bitmapImageRepForCachingDisplay(in: rect) else { return nil }
        content.cacheDisplay(in: rect, to: bitmap)
        let image = NSImage(size: rect.size)
        image.addRepresentation(bitmap)
        return image
    }

    private static func scrollViews(in view: NSView?) -> [NSScrollView] {
        guard let view else { return [] }
        return ((view as? NSScrollView).map { [$0] } ?? []) + view.subviews.flatMap(scrollViews)
    }

    // MARK: Debug

    /// What a drag did, for `drag-log`.
    private func note(_ text: @autoclosure () -> String) {
        #if DEBUG
        debugEvents.append("\(String(format: "%.3f", CACurrentMediaTime())) \(text())")
        if debugEvents.count > 300 { debugEvents.removeFirst(100) }
        #endif
    }

    #if DEBUG
    @ObservationIgnored private var debugEvents: [String] = []
    static weak var debugCurrent: SidebarDragController?
    @ObservationIgnored private var debugMoves = 0
    @ObservationIgnored private var debugIntervals: [CFTimeInterval] = []

    /// `drag-log:PATH`: the rows, the drag and how evenly its frames came, as JSON.
    func debugReport() -> [String: Any] {
        func rect(_ r: CGRect) -> [Double] { r.isNull ? [] : [r.minX, r.minY, r.width, r.height].map { Double($0) } }
        func name(_ item: MovableItem?) -> String {
            switch item {
            case .note(let id): "note:\(id)"
            case .conversation(let id): "conversation:\(id)"
            case .project(let id): "project:\(id)"
            case .botGroup(let id): "botGroup:\(id)"
            case .bot(let id): "bot:\(id)"
            case nil: "target"
            }
        }
        let rowList: [[String: Any]] = rows.values.map { row in
            ["item": name(row.item), "rail": row.rail, "full": rect(row.frames.full), "visible": rect(row.frames.visible),
             "hidden": row.hidden, "collapsed": row.collapsed, "gapBefore": Double(row.gapBefore),
             "gapAfter": Double(row.gapAfter), "highlighted": row.highlighted, "target": row.target != nil]
        }
        let sorted = debugIntervals.sorted()
        let stats: [String: Any] = [
            "frames": debugIntervals.count,
            "moves": debugMoves,
            "medianMs": sorted.isEmpty ? 0 : sorted[sorted.count / 2] * 1000,
            "maxMs": (sorted.last ?? 0) * 1000,
            "over25Ms": debugIntervals.filter { $0 > 0.025 }.count,
        ]
        var report: [String: Any] = ["rows": rowList, "rails": rails.mapValues { $0.values.map(rect) }, "stats": stats,
                                     "springs": springs.values.map { rect($0.frame) }]
        if let session {
            report["session"] = [
                "item": name(session.item), "pointer": [session.pointer.x, session.pointer.y],
                "offset": [session.offset.dx, session.offset.dy], "phase": "\(session.phase)",
                "gap": session.gap.map { [name($0.row.item), "\($0.placement)"] } ?? [],
                "into": session.into.map { name($0.row.item) } ?? "",
            ] as [String: Any]
        }
        if let lift {
            report["lift"] = ["origin": [lift.origin.x, lift.origin.y], "size": [lift.size.width, lift.size.height],
                              "scale": lift.scale, "opacity": lift.opacity] as [String: Any]
        }
        report["landings"] = debugLandings
        report["events"] = debugEvents
        return report
    }

    func debugResetStats() {
        debugIntervals = []
        debugMoves = 0
        debugLandings = []
    }

    @ObservationIgnored private var debugLandings: [[Double]] = []

    /// Once laid out, how far the row that took the lifted one's place is from where it landed.
    private func debugCheckLanding(_ item: MovableItem, rail: String, at frame: CGRect) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
            guard let row = self.rows.values.first(where: { $0.item == item && $0.rail == rail }) else {
                self.debugLandings.append([9999])
                return
            }
            let full = row.frames.full
            self.debugLandings.append([full.minX - frame.minX, full.minY - frame.minY, full.height - frame.height].map { Double($0) })
        }
    }
    #endif
}

/// Calls back on every frame the display draws, with the time since the last.
@MainActor
private final class DragTicker: NSObject {
    private var link: CADisplayLink?
    private var last: CFTimeInterval = 0
    private let onTick: (CFTimeInterval) -> Void

    init(view: NSView?, onTick: @escaping (CFTimeInterval) -> Void) {
        self.onTick = onTick
        super.init()
        link = view?.displayLink(target: self, selector: #selector(step(_:)))
        link?.add(to: .main, forMode: .common)
    }

    @objc private func step(_ link: CADisplayLink) {
        let now = link.timestamp
        let interval = last == 0 ? 0 : now - last
        last = now
        onTick(interval)
    }

    func stop() {
        link?.invalidate()
        link = nil
    }
}
