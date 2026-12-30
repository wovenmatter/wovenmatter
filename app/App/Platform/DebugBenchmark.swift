#if DEBUG
import AppKit
import QuartzCore
import Synchronization
import WovenProtocol

/// Debug builds only: the chat benchmarks `scripts/benchmark-chats.py` runs,
/// as debug requests (`bench:NAME|PATH|ARGUMENTS`) in a development instance,
/// whose server offers the stand-in runtime. Each writes what it measured to
/// PATH as JSON. Chats are seeded through the stand-in's `bench` turns, so
/// they are saved by the same path as a real runtime's.
@MainActor
final class DebugBenchmark {
    /// Asks every transcript to draw all the rows it holds, as a reader who
    /// scrolled up through them would have.
    static let drawAllRows = Notification.Name("DebugBenchmark.drawAllRows")

    static let shared = DebugBenchmark()

    /// What the workspace lets a benchmark do.
    struct Workspace {
        let model: ApplicationModel
        /// Shows a chat in the active panel, as choosing it in the sidebar does.
        let select: (String) -> Void
        /// Makes a chat ready, as pressing its row in the sidebar does.
        let prepare: (String) -> Void
        /// Lays out one panel per chat, the first in the primary panel.
        let showPanels: ([String]) -> Void
        /// Opens a link from a chat's panel in the browser pane, or changes
        /// how the pane shows; whether it shows then.
        let pane: (PaneStep) -> Bool
    }

    enum PaneStep {
        case hide, link(chat: String), expand(Bool), closeTab
    }

    var workspace: Workspace?

    /// What each chat's transcript last drew: whether its first view had
    /// arrived and how many rows it laid out.
    private var drawn: [String: (loaded: Bool, rows: Int)] = [:]
    private weak var scrollViewsOwner: NSWindow?
    private var scrollViews: [String: WeakScrollView] = [:]
    private struct WeakScrollView { weak var view: NSScrollView? }

    /// A transcript reports what it laid out for `chatID`.
    func transcriptDrew(chatID: String?, loaded: Bool, rows: Int) {
        guard let chatID else { return }
        drawn[chatID] = (loaded, rows)
        if loaded { rowsDrawn[chatID] = rows }
    }

    /// A panel put back the transcript it kept for a chat, drawn as it was.
    func panelShownAgain(_ key: AnyHashable) {
        guard let chatID = key as? String else { return }
        drawn[chatID] = (true, rowsDrawn[chatID] ?? 1)
    }

    /// The rows each chat's transcript last drew once loaded.
    private var rowsDrawn: [String: Int] = [:]

    /// A transcript appeared, or disappeared: kept ones must do both alike.
    func transcriptAppeared(_ appeared: Bool) {
        if appeared { appearances.appeared += 1 } else { appearances.disappeared += 1 }
    }

    private var appearances = (appeared: 0, disappeared: 0)

    /// A panel made a kept hierarchy again on showing it, since what it is made from changed.
    func panelMadeAgain() { madeAgain += 1 }

    /// The window asked a hidden panel to lay out, and it waited until it shows.
    func hiddenPanelLayoutPassed() { hiddenLayoutsPassed += 1 }

    private var hiddenLayoutsPassed = 0

    private var madeAgain = 0

    /// A transcript reports its scroll view.
    func transcriptScrollView(chatID: String?, _ view: NSScrollView?) {
        guard let chatID, let view else { return }
        scrollViews[chatID] = WeakScrollView(view: view)
    }

    private var activity: NSObjectProtocol?

    func handle(_ request: String) {
        let parts = request.split(separator: "|", omittingEmptySubsequences: false).map(String.init)
        guard let name = parts.first, parts.count >= 2 else { return }
        let path = parts[1]
        let arguments = Array(parts.dropFirst(2))
        // App Nap would delay the app's timers while its window is covered,
        // and every measure with them: kept off while the benchmarks run.
        if activity == nil {
            activity = ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .latencyCritical],
                                                             reason: "Chat benchmarks")
        }
        Task { @MainActor in
            var result: [String: Any]
            let window = Self.window
            let shown = (active: NSApp.isActive, visible: window?.occlusionState.contains(.visible) == true)
            switch name {
            case "ready": result = await ready()
            case "seed": result = await seed(arguments.first ?? "standard")
            case "switch": result = await switching(ids(arguments.first), passes: Int(arguments.dropFirst().first ?? "") ?? 2,
                                                    press: Double(arguments.dropFirst(2).first ?? ""))
            case "rapid": result = await rapid(ids(arguments.first), interval: Double(arguments.dropFirst().first ?? "") ?? 0.12)
            case "history": result = await history(ids(arguments.first), wheel: arguments.dropFirst().first == "wheel")
            case "scroll": result = await scrolling(ids(arguments.first), messages: Int(arguments.dropFirst().first ?? "") ?? 0)
            case "load": result = await load(ids(arguments.first), switching: ids(arguments.dropFirst().first))
            case "steady": result = await steadiness(arguments.first ?? "", messages: Int(arguments.dropFirst().first ?? "") ?? 300,
                                                     resize: arguments.dropFirst(2).first == "resize")
            case "panes": result = await panes(ids(arguments.first), messages: Int(arguments.dropFirst().first ?? "") ?? 100)
            case "stress": result = await stress(ids(arguments.first), rounds: Int(arguments.dropFirst().first ?? "") ?? 12,
                                                 interval: Double(arguments.dropFirst(2).first ?? "") ?? 0.1, path: path)
            default: result = ["error": "unknown benchmark \(name)"]
            }
            // Whether the window was in front: a covered one gets no frames to draw.
            result["window"] = ["activeBefore": shown.active, "visibleBefore": shown.visible, "activeAfter": NSApp.isActive,
                                "visibleAfter": window?.occlusionState.contains(.visible) == true]
            Self.write(result, to: path)
        }
    }

    private func ids(_ list: String?) -> [String] {
        (list ?? "").split(separator: ",").map(String.init).filter { !$0.isEmpty }
    }

    // MARK: Chats

    /// The seeded chats, by title, once the sidebar lists them.
    private func ready() async -> [String: Any] {
        guard let workspace else { return ["error": "no workspace"] }
        for _ in 0..<600 where workspace.model.workspace.workspaceOverview == nil {
            try? await Task.sleep(for: .milliseconds(100))
        }
        let chats = (workspace.model.workspace.workspaceOverview?.conversations ?? [])
            .filter { $0.title.hasPrefix("Bench ") }
            .map { ["id": $0.id, "title": $0.title] }
        return ["ready": workspace.model.workspace.workspaceOverview != nil, "chats": chats,
                "refresh": NSScreen.main?.maximumFramesPerSecond ?? 0,
                "scale": NSScreen.main?.backingScaleFactor ?? 0]
    }

    /// The chats the benchmarks read, by shape. `standard`: 40 short chats in
    /// one project, as a busy project has, 6 long tool-heavy chats and 2 long
    /// chats of long Markdown replies.
    private static func shapes(_ name: String) -> [(title: String, turns: Int, turn: String)] {
        var shapes: [(String, Int, String)] = []
        for index in 1...6 {
            shapes.append(("Bench long \(index)", 150, "bench calls=24 thoughts=3 words=320 output=2400 seed=\(index)"))
        }
        for index in 1...2 {
            shapes.append(("Bench prose \(index)", 100, "bench calls=3 thoughts=1 words=900 output=800 seed=\(100 + index)"))
        }
        for index in 1...40 {
            shapes.append(("Bench short \(index)", 3, "bench calls=6 thoughts=2 words=160 output=1200 seed=\(200 + index)"))
        }
        guard name == "small" else { return shapes }
        // A quick set for trying the benchmarks out.
        return shapes.prefix(2).map { ($0.0, 20, $0.2) } + shapes.filter { $0.0.hasPrefix("Bench short") }.prefix(8)
    }

    /// Creates the chats of `shape` that are missing, in a project of their
    /// own on this Mac, each with its turns played by the stand-in.
    private func seed(_ shape: String) async -> [String: Any] {
        guard let workspace, let thisMachine = workspace.model.machines.thisMachine?.id,
              let server = try? workspace.model.workspace.server(for: nil) else { return ["error": "not connected"] }
        let started = Date()
        // A seeded chat keeps its name, and no title runtime (a provider) is asked for one.
        guard (try? await server.call(SetSetting(key: ConversationTitles.enabledSetting, value: .bool(false)))) != nil else {
            return ["error": "could not turn chat titles off"]
        }
        let projects = (try? await server.call(ListProjects())) ?? []
        let folderID: String
        if let folder = projects.first(where: { $0.name == "Bench" })?.current(on: thisMachine) {
            folderID = folder.id
        } else {
            guard let folder = await workspace.model.workspace.createFolder(name: "Bench", machineID: thisMachine, externalRoot: nil) else {
                return ["error": "could not create the project"]
            }
            folderID = folder.id
        }
        let existing = Set(((try? await server.call(ListSessions())) ?? []).map(\.title))
        let missing = Self.shapes(shape).filter { !existing.contains($0.title) }
        // Four lanes of chats at a time, each turn after the one before has ended.
        let lanes = (0..<4).map { lane in missing.enumerated().filter { $0.offset % 4 == lane }.map(\.element) }
        let tasks = lanes.map { lane in
            Task { @MainActor in
                var made = 0
                for shape in lane where await Self.play(shape, server: server, folderID: folderID) { made += 1 }
                return made
            }
        }
        var made = 0
        for task in tasks { made += await task.value }
        await workspace.model.workspace.refresh()
        return ["seeded": made, "missing": missing.count, "seconds": Date().timeIntervalSince(started)]
    }

    /// Creates one chat and plays its turns; whether all were played.
    private static func play(_ shape: (title: String, turns: Int, turn: String), server: ServerConnection,
                             folderID: String) async -> Bool {
        guard let session = try? await server.call(CreateSession(runtime: StandInRuntimeKind.kind, title: shape.title,
                                                                 folderID: folderID)) else { return false }
        for turn in 0..<shape.turns {
            let ended = await turnEnds(server, sessionID: session.id)
            guard (try? await server.call(SendTurn(sessionID: session.id, text: shape.turn + " n=\(turn)"))) != nil else { return false }
            await waitForTurnEnd(server, sessionID: session.id, after: ended)
        }
        return true
    }

    private static func turnEnds(_ server: ServerConnection, sessionID: String) async -> Int {
        let items = (try? await server.call(SessionItems(sessionID: sessionID, beforeSequence: .max, limit: 1))) ?? []
        return items.last?.sequence ?? 0
    }

    /// Waits until the session's newest saved item is a turn's end after `sequence`.
    private static func waitForTurnEnd(_ server: ServerConnection, sessionID: String, after sequence: Int) async {
        for _ in 0..<12_000 {
            let items = (try? await server.call(SessionItems(sessionID: sessionID, beforeSequence: .max, limit: 1))) ?? []
            if let last = items.last, last.sequence > sequence, case .notice(let notice) = last.content, notice.kind == .turnEnded {
                return
            }
            try? await Task.sleep(for: .milliseconds(20))
        }
    }

    // MARK: Switching

    /// Shows each chat in turn in the active panel, `passes` times through
    /// the list: the time from the choice to the first frame after its
    /// transcript laid out its rows, and what arrived from the servers meanwhile.
    /// With `press`, each is chosen as a click does: its row pressed, and let
    /// go `press` seconds later; the time is from letting go.
    private func switching(_ chats: [String], passes: Int, press: Double? = nil) async -> [String: Any] {
        guard let workspace else { return ["error": "no workspace"] }
        let passedStart = hiddenLayoutsPassed
        var runs: [[String: Any]] = []
        for pass in 0..<max(1, passes) {
            for chat in chats {
                try? await Task.sleep(for: .milliseconds(400))
                if let press {
                    workspace.prepare(chat)
                    try? await Task.sleep(for: .seconds(press))
                }
                let bytes = SocketTransport.receivedBytes.load(ordering: .relaxed)
                let meter = MainThreadMeter()
                meter.start()
                let start = CACurrentMediaTime()
                drawn[chat] = nil
                workspace.select(chat)
                let (laidOut, loaded) = await waitUntilDrawn(chat, timeout: 10)
                let frame = await nextFrame()
                meter.stop()
                runs.append(["pass": pass, "chat": chat, "laidOutMs": laidOut.map { ($0 - start) * 1000 } ?? -1,
                             "loadedMs": loaded.map { ($0 - start) * 1000 } ?? -1,
                             "frameMs": laidOut == nil ? -1 : (frame - start) * 1000,
                             "rows": drawn[chat]?.rows ?? 0,
                             "bytes": SocketTransport.receivedBytes.load(ordering: .relaxed) - bytes,
                             "longestStallMs": meter.longest * 1000])
            }
        }
        return ["runs": runs, "appeared": appearances.appeared, "disappeared": appearances.disappeared,
                "madeAgain": madeAgain, "hiddenLayoutsPassed": hiddenLayoutsPassed - passedStart]
    }

    /// Chooses each chat `interval` seconds after the one before, as a person
    /// clicking down the sidebar does, then waits for the last: how long each
    /// took to show (or that the next click came first), and how the main
    /// thread kept up.
    private func rapid(_ chats: [String], interval: Double) async -> [String: Any] {
        guard let workspace else { return ["error": "no workspace"] }
        try? await Task.sleep(for: .milliseconds(500))
        let meter = MainThreadMeter()
        let lateness = LatenessProbe()
        meter.start()
        lateness.start()
        var starts: [String: CFTimeInterval] = [:]
        var shownAt: [String: CFTimeInterval] = [:]
        for chat in chats { drawn[chat] = nil }
        let begin = CACurrentMediaTime()
        for (index, chat) in chats.enumerated() {
            let due = begin + Double(index) * interval
            while CACurrentMediaTime() < due {
                for (id, start) in starts where shownAt[id] == nil && (drawn[id]?.loaded == true && drawn[id]?.rows ?? 0 > 0) {
                    shownAt[id] = CACurrentMediaTime()
                    _ = start
                }
                try? await Task.sleep(for: .milliseconds(2))
            }
            starts[chat] = CACurrentMediaTime()
            workspace.select(chat)
        }
        let last = chats.last ?? ""
        let (lastShown, _) = await waitUntilDrawn(last, timeout: 10)
        let frame = await nextFrame()
        meter.stop()
        lateness.stop()
        let clicks: [[String: Any]] = chats.map { chat in
            ["chat": chat, "shownMs": shownAt[chat].map { ($0 - starts[chat]!) * 1000 } ?? -1]
        }
        return ["clicks": clicks, "lastFrameMs": lastShown == nil ? -1 : (frame - starts[last]!) * 1000,
                "totalSeconds": CACurrentMediaTime() - begin, "busyFraction": meter.busyFraction,
                "longestStallMs": meter.longest * 1000, "lateness": lateness.summary]
    }

    /// When the chat's transcript laid out its rows, and when its store first
    /// had its view (from a cache, the library or the owner) on the way.
    private func waitUntilDrawn(_ chat: String, timeout: Double) async -> (drawn: CFTimeInterval?, loaded: CFTimeInterval?) {
        let deadline = CACurrentMediaTime() + timeout
        var loaded: CFTimeInterval?
        while CACurrentMediaTime() < deadline {
            if loaded == nil, workspace?.model.sessions.conversationState(for: chat)?.hasLoaded == true { loaded = CACurrentMediaTime() }
            if let shown = drawn[chat], shown.loaded, shown.rows > 0 { return (CACurrentMediaTime(), loaded ?? CACurrentMediaTime()) }
            await Task.yield()
            try? await Task.sleep(for: .microseconds(500))
        }
        return (nil, loaded)
    }

    /// The time of the next display frame.
    private func nextFrame() async -> CFTimeInterval {
        await withCheckedContinuation { continuation in
            FrameWaiter.wait(on: Self.window?.contentView) { continuation.resume(returning: $0) }
        }
    }

    private static var window: NSWindow? {
        NSApp.windows.first { $0.isVisible && $0.contentView != nil && $0.frame.width > 400 }
    }

    // MARK: Scrolling

    /// Reopens a long chat, then repeatedly goes to the top as a reader
    /// does. Unlike the scroll timing benchmark this never loads a page
    /// directly or forces the transcript to draw its held rows.
    private func history(_ chats: [String], wheel: Bool) async -> [String: Any] {
        guard let workspace, let chat = chats.first, let other = chats.last, chat != other else {
            return ["error": "history needs two chats"]
        }
        workspace.showPanels([chat])
        for id in [chat, other, chat] {
            workspace.select(id)
            _ = await waitUntilDrawn(id, timeout: 5)
            try? await Task.sleep(for: .milliseconds(400))
        }
        guard let session = workspace.model.sessions.conversationState(for: chat),
              let view = scrollViews[chat]?.view, view.window != nil else { return ["error": "no transcript"] }
        let meter = MainThreadMeter()
        meter.start()
        defer { meter.stop() }
        var steps: [[String: Int]] = []
        let deadline = CACurrentMediaTime() + 60
        while CACurrentMediaTime() < deadline {
            let count = drawn[chat]?.rows ?? 0
            let offset = Int(view.contentView.bounds.minY)
            steps.append(["rows": count, "messages": session.messages.count, "offset": offset,
                          "views": Self.count(view.documentView)])
            // Completion reports remain in the store without taking a row.
            let allRows = ConversationMessageRow.rows(of: session).count
            // The stand-in numbers each question from zero. Reaching the
            // top of a truncated snapshot must not count as completion.
            if !session.hasOlderMessages, count == allRows, session.messages.first?.content.hasSuffix(" n=0") == true,
               abs(offset) <= 1 {
                return ["complete": true, "steps": steps, "longestStallMs": meter.longest * 1000]
            }
            if wheel {
                let feed = WheelFeed(scrollView: view, gestures: [(130, 24)], momentum: 16)
                _ = await feed.run(until: deadline) { await self.nextFrame() }
            } else {
                NotificationCenter.default.post(name: DebugNavigationSignal.name, object: "scroll-y:0")
            }
            try? await Task.sleep(for: .milliseconds(200))
            if count == drawn[chat]?.rows {
                try? await Task.sleep(for: .seconds(1))
                if count == drawn[chat]?.rows, offset <= 1 { break }
            }
        }
        return ["complete": false, "steps": steps, "longestStallMs": meter.longest * 1000]
    }

    /// Lays out a panel per chat, brings each to at least `messages`
    /// messages by paging back, then scrolls the first panel's transcript up
    /// and down with trackpad events: each frame's interval and the main
    /// thread's work in it.
    private func scrolling(_ chats: [String], messages: Int) async -> [String: Any] {
        guard let workspace, let target = chats.first else { return ["error": "no workspace"] }
        workspace.showPanels(chats)
        for chat in chats { _ = await waitUntilDrawn(chat, timeout: 15) }
        // Each with its first view, so it is known whether it has older messages.
        for chat in chats {
            for _ in 0..<1_500 where workspace.model.sessions.conversationState(for: chat)?.hasLoaded != true {
                try? await Task.sleep(for: .milliseconds(10))
            }
        }
        // Paging back is measured too, and stops after a few minutes: what
        // had arrived by then is scrolled.
        let pagingStarted = CACurrentMediaTime()
        let pagingMeter = MainThreadMeter()
        pagingMeter.start()
        var pages = 0
        if messages > 0 {
            for chat in chats {
                guard let session = workspace.model.sessions.conversationState(for: chat) else { continue }
                var rounds = 0
                while session.messages.count < messages, session.hasOlderMessages, rounds < 200,
                      CACurrentMediaTime() - pagingStarted < Self.pagingLimit {
                    _ = await session.loadOlderMessages()
                    rounds += 1
                    pages += 1
                    try? await Task.sleep(for: .milliseconds(50))
                }
            }
        }
        pagingMeter.stop()
        NotificationCenter.default.post(name: Self.drawAllRows, object: nil)
        let paging: [String: Any] = ["seconds": CACurrentMediaTime() - pagingStarted, "pages": pages,
                                     "longestStallMs": pagingMeter.longest * 1000]
        try? await Task.sleep(for: .seconds(2))
        guard let scrollView = scrollViews[target]?.view, let window = scrollView.window else { return ["error": "no transcript"] }
        let counted = workspace.model.sessions.conversationState(for: target)?.messages.count ?? 0
        let viewsBefore = Self.count(window.contentView)
        let recorder = FrameRecorder(view: scrollView)
        let feed = WheelFeed(scrollView: scrollView, gestures: [(+18, 150), (-18, 150), (+30, 90), (-30, 90)])
        recorder.start()
        let posted = await feed.run(until: CACurrentMediaTime() + Self.scrollLimit) { await self.nextFrame() }
        try? await Task.sleep(for: .milliseconds(300))
        recorder.stop()
        return ["frames": recorder.summary, "messages": counted, "panels": chats.count, "paging": paging,
                "events": feed.count, "posted": posted,
                "nsviews": viewsBefore, "nsviewsAfter": Self.count(window.contentView),
                "refresh": NSScreen.main?.maximumFramesPerSecond ?? 0]
    }

    /// Brings one chat to at least `messages` messages, narrows the window
    /// when `resize`, then scrolls up from where it is a trackpad step at a
    /// time: how far what shows moved beyond each step. Rows standing in at
    /// heights from another width would move it as they are drawn.
    private func steadiness(_ chat: String, messages: Int, resize: Bool) async -> [String: Any] {
        guard let workspace else { return ["error": "no workspace"] }
        workspace.showPanels([chat])
        _ = await waitUntilDrawn(chat, timeout: 15)
        guard let session = workspace.model.sessions.conversationState(for: chat) else { return ["error": "no chat"] }
        for _ in 0..<1_500 where !session.hasLoaded { try? await Task.sleep(for: .milliseconds(10)) }
        var rounds = 0
        while session.messages.count < messages, session.hasOlderMessages, rounds < 200 {
            _ = await session.loadOlderMessages()
            rounds += 1
            try? await Task.sleep(for: .milliseconds(50))
        }
        NotificationCenter.default.post(name: Self.drawAllRows, object: nil)
        try? await Task.sleep(for: .seconds(2))
        guard let scrollView = scrollViews[chat]?.view, let window = scrollView.window,
              let document = scrollView.documentView, scrollView.contentView.isFlipped else { return ["error": "no transcript"] }
        let clip = scrollView.contentView
        // From the end, where a chat opens: everything above stands in.
        for _ in 0..<10 { _ = await nextFrame() }
        let frame = window.frame
        if resize {
            window.setFrame(NSRect(x: frame.minX, y: frame.minY, width: frame.width - 360, height: frame.height), display: true)
            for _ in 0..<20 { _ = await nextFrame() }
            try? await Task.sleep(for: .seconds(1))
        }
        let step: CGFloat = 240
        var moves: [Double] = []
        /// How far the scroll view moved for each step, beside it.
        var scrolls: [Double] = []
        for _ in 0..<60 where clip.bounds.minY > 0 {
            // A reply that shows, followed across the step: it stays drawn,
            // since what is drawn reaches well past what shows. A long reply
            // can be taller than what shows, its top above it.
            guard let reference = Self.replies(in: document).first(where: {
                let frame = $0.convert($0.bounds, to: clip)
                return frame.maxY > clip.bounds.minY && frame.minY < clip.bounds.maxY
            }) else { break }
            let before = reference.convert(reference.bounds, to: clip).minY - clip.bounds.minY
            let scrolled = min(step, clip.bounds.minY)
            let offset = clip.bounds.minY
            // A trackpad's step up, as a reader scrolls: the scroll view
            // takes it as its own, where a move set on it directly is undone.
            let feed = WheelFeed(scrollView: scrollView, gestures: [(20, Int(step / 20))])
            _ = await feed.run(until: CACurrentMediaTime() + 5) { await self.nextFrame() }
            for _ in 0..<3 { _ = await nextFrame() }
            guard reference.window != nil else { continue }
            let after = reference.convert(reference.bounds, to: clip).minY - clip.bounds.minY
            moves.append(Double(abs(after - (before + scrolled))))
            scrolls.append(Double(offset - clip.bounds.minY))
        }
        if resize { window.setFrame(frame, display: true) }
        return ["steps": moves.count, "maxMove": moves.max() ?? 0, "moved": moves.filter { $0 > 1 }.count,
                "moves": moves.map { ($0 * 10).rounded() / 10 }, "scrolls": scrolls.map { ($0 * 10).rounded() / 10 },
                "messages": session.messages.count]
    }

    /// Reads the middle of the last chat, beside the others when there are
    /// more, while a link opens the browser pane beside it, the pane fills the
    /// window, goes back beside the chat and closes: how far each moved the
    /// line at the top of what shows, and the main thread's longest stall.
    private func panes(_ chats: [String], messages: Int) async -> [String: Any] {
        guard let workspace, let chat = chats.last else { return ["error": "no workspace or chat"] }
        _ = workspace.pane(.hide)
        workspace.showPanels(chats)
        _ = await waitUntilDrawn(chat, timeout: 15)
        guard let session = workspace.model.sessions.conversationState(for: chat) else { return ["error": "no chat"] }
        for _ in 0..<1_500 where !session.hasLoaded { try? await Task.sleep(for: .milliseconds(10)) }
        for _ in 0..<200 where session.messages.count < messages && session.hasOlderMessages {
            _ = await session.loadOlderMessages()
        }
        NotificationCenter.default.post(name: Self.drawAllRows, object: nil)
        try? await Task.sleep(for: .seconds(2))
        guard let document = scrollViews[chat]?.view?.documentView else { return ["error": "no transcript"] }
        // The middle of the reply nearest the chat's.
        let middles = Self.replies(in: document).map { $0.convert($0.bounds, to: document).midY }
        let middle = middles.min { abs($0 - document.frame.height / 2) < abs($1 - document.frame.height / 2) } ?? 0
        NotificationCenter.default.post(name: DebugNavigationSignal.name, object: "scroll-y:\(Int(middle))")
        try? await Task.sleep(for: .seconds(1))
        guard let clip = scrollViews[chat]?.view?.contentView,
              let line = Self.replies(in: document).lazy.compactMap({ Line(atTopOf: clip, in: $0) }).first else {
            return ["error": "no line to follow"]
        }
        let top = line.top(in: clip) ?? 0
        var steps: [[String: Any]] = []
        for (name, step) in [("open", PaneStep.link(chat: chat)), ("expand", .expand(true)), ("restore", .expand(false)),
                             ("close", .closeTab)] {
            let meter = MainThreadMeter()
            meter.start()
            let shows = workspace.pane(step)
            // Such as at the most tabs there can be.
            if name == "open", !shows { return ["error": "the browser did not open"] }
            try? await Task.sleep(for: .seconds(2))
            meter.stop()
            // The browser fills the window: no chat shows.
            if name == "expand" { continue }
            let clip = scrollViews[chat]?.view?.contentView
            let now = clip.flatMap { clip in
                Self.replies(in: clip).lazy.compactMap { line.found(in: $0)?.top(in: clip) }.first
            }
            steps.append(["step": name, "move": now.map { Double(abs($0 - top)) } ?? -1, "width": Double(clip?.bounds.width ?? 0),
                          "fromEnd": Double((clip?.documentRect.maxY ?? 0) - (clip?.bounds.maxY ?? 0)),
                          "sameTranscript": clip?.documentView === document, "longestStallMs": meter.longest * 1000])
        }
        return ["steps": steps, "top": Double(top), "messages": session.messages.count]
    }

    /// A line of a reply, by its text, so it is the same line in a transcript made again.
    @MainActor private struct Line {
        let text: String
        let character: Int
        let view: ConversationResponseViewport

        init?(atTopOf clip: NSView, in view: NSView) {
            guard let view = view as? ConversationResponseViewport, let layout = view.textView.layoutManager,
                  let container = view.textView.textContainer else { return nil }
            let frame = view.convert(view.bounds, to: clip)
            guard frame.minY < clip.bounds.minY, frame.maxY > clip.bounds.minY + 40 else { return nil }
            let glyph = layout.glyphIndex(for: NSPoint(x: 0, y: clip.bounds.minY - frame.minY + 1), in: container)
            self.init(text: view.textView.string, character: layout.characterIndexForGlyph(at: glyph), view: view)
        }

        private init(text: String, character: Int, view: ConversationResponseViewport) {
            self.text = text
            self.character = character
            self.view = view
        }

        func found(in other: NSView) -> Line? {
            guard let other = other as? ConversationResponseViewport, other.textView.string == text else { return nil }
            return Line(text: text, character: character, view: other)
        }

        /// Where the line starts below the top of what shows.
        func top(in clip: NSView) -> CGFloat? {
            guard let layout = view.textView.layoutManager else { return nil }
            let line = layout.lineFragmentRect(forGlyphAt: layout.glyphIndexForCharacter(at: character), effectiveRange: nil)
            return view.convert(line.origin, to: clip).y - clip.bounds.minY
        }
    }

    /// Clicks down the sidebar quickly, each chat pressed and let go, then
    /// flicks the last one's transcript up hard with a trackpad's momentum,
    /// as a reader hunting for an older message does, `rounds` times with
    /// the chats in a new order each time: the main thread's longest stall,
    /// and whether it stopped answering. A watchdog off the main thread
    /// writes the result itself if it never answers again.
    private func stress(_ chats: [String], rounds: Int, interval: Double, path: String) async -> [String: Any] {
        guard let workspace, chats.count > 1 else { return ["error": "no workspace or chats"] }
        let watchdog = MainThreadWatchdog(path: path)
        let meter = MainThreadMeter()
        let lateness = LatenessProbe()
        let guardsBefore = scrollGuards
        scrollGuards.mostInTurn = 0
        watchdog.start()
        meter.start()
        lateness.start()
        var generator = SystemRandomNumberGenerator()
        var flicks = 0
        var flicked: [[String: Any]] = []
        for round in 0..<max(1, rounds) {
            watchdog.note("round \(round)")
            let order = chats.shuffled(using: &generator)
            for chat in order {
                workspace.prepare(chat)
                try? await Task.sleep(for: .seconds(interval * 0.4))
                workspace.select(chat)
                try? await Task.sleep(for: .seconds(interval * 0.6))
            }
            guard let last = order.last else { continue }
            // Flicked as soon as it shows, while it may still be laying out and paging.
            _ = await waitUntilDrawn(last, timeout: 3)
            guard let scrollView = scrollViews[last]?.view, scrollView.window != nil else { continue }
            watchdog.note("round \(round) flick \(last)")
            let top = scrollView.contentView.bounds.minY
            // Flicks of every strength and length, so where each stops falls
            // anywhere across the steps that draw older rows; some from the
            // latest reply, where the transcript follows it.
            for flick in 0..<Int.random(in: 2...5, using: &generator) {
                if flick > 0, Bool.random(using: &generator) {
                    NotificationCenter.default.post(name: DebugNavigationSignal.name, object: "scroll-end")
                    try? await Task.sleep(for: .milliseconds(Int.random(in: 60...400, using: &generator)))
                }
                let feed = WheelFeed(scrollView: scrollView,
                                     gestures: [(Int32.random(in: 30...120, using: &generator), Int.random(in: 3...8, using: &generator))],
                                     momentum: Int.random(in: 20...90, using: &generator))
                _ = await feed.run(until: CACurrentMediaTime() + 4) { await self.nextFrame() }
                flicks += 1
                try? await Task.sleep(for: .milliseconds(Int.random(in: 0...250, using: &generator)))
            }
            // How far the flicks took it up, and how tall the transcript is then.
            flicked.append(["chat": last, "moved": Double(top - scrollView.contentView.bounds.minY),
                            "height": Double(scrollView.documentView?.frame.height ?? 0)])
            try? await Task.sleep(for: .milliseconds(600))
        }
        watchdog.note("settling")
        try? await Task.sleep(for: .seconds(2))
        meter.stop()
        lateness.stop()
        watchdog.stop()
        return ["rounds": rounds, "flicks": flicks, "flicked": flicked, "longestStallMs": meter.longest * 1000,
                "busyFraction": meter.busyFraction, "lateness": lateness.summary,
                "watchdog": watchdog.summary, "hung": watchdog.hung,
                "scrollGuards": ["refused": scrollGuards.refused - guardsBefore.refused,
                                 "mostWriteBacksInTurn": scrollGuards.mostInTurn]]
    }

    /// How often transcripts refused a scroll view's write-back past the
    /// most one turn of the main run loop takes, and the most write-backs
    /// that changed a position in one turn.
    private var scrollGuards = (refused: 0, mostInTurn: 0)

    func scrollWriteRefused() { scrollGuards.refused += 1 }
    func scrollWritesInTurn(_ count: Int) { scrollGuards.mostInTurn = max(scrollGuards.mostInTurn, count) }

    private static func replies(in view: NSView) -> [NSView] {
        if view is ConversationResponseViewport { return [view] }
        return view.subviews.flatMap { replies(in: $0) }
    }

    private static let pagingLimit: CFTimeInterval = 180
    /// How long scrolling is fed: past it, what was measured is reported.
    private static let scrollLimit: CFTimeInterval = 60

    private static func count(_ view: NSView?) -> Int {
        guard let view else { return 0 }
        return 1 + view.subviews.reduce(0) { $0 + count($1) }
    }

    // MARK: Load

    /// Starts a long, slow `bench` turn in each of `running` (chats not on
    /// screen), and while they run: how late the main thread answers, its
    /// longest stall, and how long switching between `switching` takes.
    private func load(_ running: [String], switching chats: [String]) async -> [String: Any] {
        guard let workspace, let server = try? workspace.model.workspace.server(for: nil) else { return ["error": "not connected"] }
        for chat in running {
            _ = try? await server.call(SendTurn(sessionID: chat, text: "bench calls=600 thoughts=60 words=200 output=1500 pace=60"))
        }
        try? await Task.sleep(for: .seconds(3))
        let meter = MainThreadMeter()
        let lateness = LatenessProbe()
        let passedStart = hiddenLayoutsPassed
        meter.start()
        lateness.start()
        try? await Task.sleep(for: .seconds(15))
        meter.stop()
        lateness.stop()
        let idle: [String: Any] = ["busyFraction": meter.busyFraction, "longestStallMs": meter.longest * 1000,
                                   "lateness": lateness.summary, "hiddenLayoutsPassed": hiddenLayoutsPassed - passedStart]
        let switched = await switching(chats, passes: 2)
        for chat in running { _ = try? await server.call(InterruptTurn(sessionID: chat)) }
        return ["running": running.count, "idle": idle, "switch": switched]
    }

    nonisolated static func write(_ value: [String: Any], to path: String) {
        guard let data = try? JSONSerialization.data(withJSONObject: value, options: [.prettyPrinted, .sortedKeys]) else { return }
        try? data.write(to: URL(fileURLWithPath: path), options: .atomic)
    }
}

/// The stand-in runtime's kind, as the dev server names it.
private enum StandInRuntimeKind {
    static let kind = RuntimeKind(rawValue: "standIn")
}

// MARK: Measuring

/// How much of the time the main thread is busy, and its longest busy stretch.
@MainActor
private final class MainThreadMeter {
    private var observer: CFRunLoopObserver?
    private var busySince: CFTimeInterval?
    private var started: CFTimeInterval = 0
    private var ended: CFTimeInterval = 0
    private var busy: CFTimeInterval = 0
    private(set) var longest: CFTimeInterval = 0

    var busyFraction: Double { ended > started ? busy / (ended - started) : 0 }

    func start() {
        started = CACurrentMediaTime()
        busySince = started
        let observer = CFRunLoopObserverCreateWithHandler(
            nil, CFRunLoopActivity.afterWaiting.rawValue | CFRunLoopActivity.beforeWaiting.rawValue, true, 0
        ) { [weak self] _, activity in
            MainActor.assumeIsolated { self?.note(activity) }
        }
        self.observer = observer
        CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)
    }

    private func note(_ activity: CFRunLoopActivity) {
        let now = CACurrentMediaTime()
        if activity == .afterWaiting {
            busySince = now
        } else if let since = busySince {
            busy += now - since
            longest = max(longest, now - since)
            busySince = nil
        }
    }

    func stop() {
        if let since = busySince { note(.beforeWaiting); _ = since }
        ended = CACurrentMediaTime()
        if let observer { CFRunLoopRemoveObserver(CFRunLoopGetMain(), observer, .commonModes) }
        observer = nil
    }
}

/// How late the main thread runs work asked for every 10 ms: what a click
/// or a keystroke waits.
@MainActor
private final class LatenessProbe {
    private var samples: [Double] = []
    private var running = false

    func start() {
        running = true
        schedule()
    }

    private func schedule() {
        guard running else { return }
        let due = CACurrentMediaTime() + 0.01
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.01) { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.running else { return }
                self.samples.append(max(0, CACurrentMediaTime() - due) * 1000)
                self.schedule()
            }
        }
    }

    func stop() { running = false }

    var summary: [String: Double] { Percentiles.of(samples) }
}

/// Asks the main thread to answer every 20 ms from a thread of its own: the
/// longest it took, and whether it stopped answering for `hangSeconds`. A
/// main thread that never answers again cannot write the result, so the
/// watchdog writes it to `path` itself, with the last step noted.
private final class MainThreadWatchdog: Sendable {
    private static let hangSeconds: Double = 3
    private let path: String
    private let state = Mutex<(answered: Int, running: Bool, longest: Double, hung: Bool, step: String)>(
        (0, false, 0, false, ""))

    init(path: String) { self.path = path }

    var hung: Bool { state.withLock { $0.hung } }
    var summary: [String: Any] { state.withLock { ["longestAnswerMs": $0.longest * 1000, "hung": $0.hung] } }

    func note(_ step: String) { state.withLock { $0.step = step } }

    func start() {
        state.withLock { $0.running = true }
        let thread = Thread { [self] in watch() }
        thread.name = "Benchmark watchdog"
        thread.start()
    }

    func stop() { state.withLock { $0.running = false } }

    private func watch() {
        var asked = 0
        while state.withLock({ $0.running }) {
            asked += 1
            let target = asked
            let sent = CACurrentMediaTime()
            DispatchQueue.main.async { [self] in state.withLock { $0.answered = target } }
            var reported = false
            while true {
                let (answered, running) = state.withLock { ($0.answered, $0.running) }
                if answered >= target || !running { break }
                usleep(2_000)
                let waited = CACurrentMediaTime() - sent
                if waited > Self.hangSeconds, !reported {
                    reported = true
                    let step = state.withLock { state in
                        state.hung = true
                        return state.step
                    }
                    DebugBenchmark.write(["hung": true, "step": step, "stalledSeconds": waited], to: path)
                }
            }
            let waited = CACurrentMediaTime() - sent
            state.withLock { $0.longest = max($0.longest, waited) }
            usleep(20_000)
        }
    }
}

enum Percentiles {
    static func of(_ values: [Double]) -> [String: Double] {
        guard !values.isEmpty else { return [:] }
        let sorted = values.sorted()
        func at(_ p: Double) -> Double { sorted[min(sorted.count - 1, Int(Double(sorted.count - 1) * p))] }
        return ["p50": at(0.5), "p95": at(0.95), "p99": at(0.99), "max": sorted.last ?? 0, "count": Double(sorted.count)]
    }
}

/// Each display frame's interval and the main thread's busy time within it.
@MainActor
private final class FrameRecorder: NSObject {
    private weak var view: NSView?
    private var link: CADisplayLink?
    private var last: CFTimeInterval?
    private var intervals: [Double] = []
    private var work: [Double] = []
    private let meter = BusyAccumulator()

    init(view: NSView) { self.view = view }

    func start() {
        meter.start()
        link = view?.displayLink(target: self, selector: #selector(tick(_:)))
        link?.add(to: .main, forMode: .common)
    }

    @objc private func tick(_ link: CADisplayLink) {
        let now = link.timestamp
        if let last { intervals.append((now - last) * 1000) }
        last = now
        work.append(meter.take() * 1000)
    }

    func stop() {
        link?.invalidate()
        link = nil
        meter.stop()
    }

    var summary: [String: Any] {
        let nominal = 1000.0 / Double(NSScreen.main?.maximumFramesPerSecond ?? 60)
        return ["interval": Percentiles.of(intervals), "work": Percentiles.of(Array(work.dropFirst())),
                "hitches": intervals.filter { $0 > nominal * 1.5 }.count, "frames": intervals.count,
                "nominalMs": nominal]
    }
}

/// Busy time on the main thread since it was last taken.
@MainActor
private final class BusyAccumulator {
    private var observer: CFRunLoopObserver?
    private var busySince: CFTimeInterval?
    private var busy: CFTimeInterval = 0

    func start() {
        busySince = CACurrentMediaTime()
        let observer = CFRunLoopObserverCreateWithHandler(
            nil, CFRunLoopActivity.afterWaiting.rawValue | CFRunLoopActivity.beforeWaiting.rawValue, true, 0
        ) { [weak self] _, activity in
            MainActor.assumeIsolated {
                guard let self else { return }
                let now = CACurrentMediaTime()
                if activity == .afterWaiting { self.busySince = now }
                else if let since = self.busySince { self.busy += now - since; self.busySince = nil }
            }
        }
        self.observer = observer
        CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)
    }

    func take() -> CFTimeInterval {
        let now = CACurrentMediaTime()
        if let since = busySince { busy += now - since; busySince = now }
        defer { busy = 0 }
        return busy
    }

    func stop() {
        if let observer { CFRunLoopRemoveObserver(CFRunLoopGetMain(), observer, .commonModes) }
        observer = nil
    }
}

/// Calls back once, at the next display frame of a view.
@MainActor
private final class FrameWaiter: NSObject {
    private static var waiting: Set<FrameWaiter> = []
    private var link: CADisplayLink?
    private var done: ((CFTimeInterval) -> Void)?

    static func wait(on view: NSView?, _ done: @escaping (CFTimeInterval) -> Void) {
        guard let view else { return done(CACurrentMediaTime()) }
        let waiter = FrameWaiter()
        waiter.done = done
        waiter.link = view.displayLink(target: waiter, selector: #selector(tick(_:)))
        waiter.link?.add(to: .main, forMode: .common)
        waiting.insert(waiter)
    }

    @objc private func tick(_ link: CADisplayLink) {
        link.invalidate()
        done?(CACurrentMediaTime())
        done = nil
        Self.waiting.remove(self)
    }
}

/// Trackpad scroll gestures, posted to the app's own event queue from a
/// timer off the main thread at the display's rate, so they queue as real
/// input does while the main thread is busy.
@MainActor
private final class WheelFeed {
    private let point: CGPoint
    private let local: CGPoint
    private let windowNumber: Int
    private let schedule: [(scroll: Int64, momentum: Int64, delta: Int32)]

    /// `gestures`: each a delta per event (positive scrolls up) and how many
    /// events. With `momentum`, each gesture lets go into up to that many
    /// momentum events, slowing as a trackpad's flick does.
    init(scrollView: NSScrollView, gestures: [(Int32, Int)], momentum: Int = 0) {
        let window = scrollView.window
        let inWindow = scrollView.convert(NSPoint(x: scrollView.bounds.midX, y: scrollView.bounds.midY), to: nil)
        let onScreen = window?.convertPoint(toScreen: inWindow) ?? .zero
        let height = NSScreen.screens.first?.frame.height ?? 0
        point = CGPoint(x: onScreen.x, y: height - onScreen.y)
        local = CGPoint(x: inWindow.x, y: (window?.contentView?.frame.height ?? 0) - inWindow.y)
        windowNumber = window?.windowNumber ?? 0
        var schedule: [(Int64, Int64, Int32)] = []
        for (delta, count) in gestures {
            schedule.append((1, 0, 0))
            for _ in 0..<count { schedule.append((2, 0, delta)) }
            schedule.append((4, 0, 0))
            guard momentum > 0 else { continue }
            var speed = Double(delta)
            schedule.append((0, 1, delta))
            for _ in 0..<momentum where abs(speed) >= 1 {
                speed *= 0.95
                schedule.append((0, 2, Int32(speed.rounded())))
            }
            schedule.append((0, 3, 0))
        }
        self.schedule = schedule
    }

    var count: Int { schedule.count }

    /// Posts one event each display frame, as a trackpad's events reach a
    /// busy app coalesced rather than queued behind its work, until
    /// `deadline`; then ends the gesture. How many events it posted.
    @MainActor func run(until deadline: CFTimeInterval, nextFrame: () async -> CFTimeInterval) async -> Int {
        let events = schedule.compactMap { make(scroll: $0.scroll, momentum: $0.momentum, delta: $0.delta) }
        var posted = 0
        for event in events {
            guard CACurrentMediaTime() < deadline else {
                // The last event ends the gesture, so the transcript stops scrolling.
                if let last = events.last { NSApp.postEvent(last, atStart: false) }
                break
            }
            NSApp.postEvent(event, atStart: false)
            posted += 1
            _ = await nextFrame()
        }
        return posted
    }

    private typealias SetWindowLocation = @convention(c) (CGEvent, CGPoint) -> Void
    private static let setWindowLocation: SetWindowLocation? =
        dlsym(dlopen(nil, RTLD_NOW), "CGEventSetWindowLocation").map { unsafeBitCast($0, to: SetWindowLocation.self) }

    private func make(scroll: Int64, momentum: Int64, delta: Int32) -> NSEvent? {
        guard let event = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1,
                                  wheel1: delta, wheel2: 0, wheel3: 0) else { return nil }
        event.location = point
        event.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
        event.setIntegerValueField(.scrollWheelEventScrollPhase, value: scroll)
        event.setIntegerValueField(.scrollWheelEventMomentumPhase, value: momentum)
        event.setIntegerValueField(.scrollWheelEventPointDeltaAxis1, value: Int64(delta))
        event.setDoubleValueField(.scrollWheelEventFixedPtDeltaAxis1, value: Double(delta))
        event.setIntegerValueField(.mouseEventWindowUnderMousePointer, value: Int64(windowNumber))
        event.setIntegerValueField(.mouseEventWindowUnderMousePointerThatCanHandleThisEvent, value: Int64(windowNumber))
        // The field NSEvent takes its window from.
        if let field = CGEventField(rawValue: 51) { event.setIntegerValueField(field, value: Int64(windowNumber)) }
        // Where in the window, as the window server sets it.
        Self.setWindowLocation?(event, local)
        return NSEvent(cgEvent: event)
    }

}
#endif
