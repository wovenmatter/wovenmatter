import AppKit
import ApplicationServices
import AVFoundation
import CoreGraphics
import Foundation
import Observation

/// One-time permission setup (Settings → Permissions & Access). Sessions are
/// often started from another machine while nobody is at this Mac, so every
/// permission a session may need is granted here once, ahead of time.
///
/// macOS attributes privacy permissions to the responsible app. The window, the
/// server it starts from the same signed program and the harness processes the
/// server spawns all share this app's bundle identity, so one grant covers them;
/// see docs/MAC_ACCESS.md. The server reports each Mac's status to the others.
@MainActor @Observable
final class MacAccessSetupModel {
    typealias Item = MacAccessStatus.Item
    typealias State = MacAccessStatus.State

    /// What the page shows for one permission. Local presentation only: the
    /// reported `MacAccessStatus` keeps its three states.
    enum Access: Equatable, Sendable {
        case allowed
        case notAllowed
        /// Known to be switched off in System Settings (Microphone, Automation).
        case turnedOff
        /// Requested this launch and still not visible to the running app.
        case needsReopen
    }

    /// Prompt-free observations: wire states plus what macOS says is denied.
    struct Probe: Equatable {
        var states: [Item: State]
        var turnedOff: Set<Item> = []
    }

    enum AutomationResult: Equatable, Sendable { case allowed, notAsked, denied }

    static let shared = MacAccessSetupModel(observesActivation: true)
    static let storageKey = "wovenmatter.mac-access"
    /// Posted to open Settings → Permissions & Access from anywhere in the app.
    nonisolated static let openSettingsNotification = Notification.Name("wovenmatter.open-permissions-settings")
    nonisolated static func openSettings() { NotificationCenter.default.post(name: openSettingsNotification, object: nil) }
    /// The order the page lists permissions in and "Allow all" asks: in-app
    /// prompts first, then System Settings switches.
    static let setupOrder: [Item] = [.microphone, .automation, .fullDiskAccess, .accessibility, .screenRecording]
    /// macOS often applies these to a running app only after it is reopened.
    static let reopenSensitive: Set<Item> = [.accessibility, .screenRecording]
    /// Apps agents most often control. Others prompt the first time an agent uses them.
    static let automationTargets: [(bundleID: String, path: String?)] = [
        ("com.apple.systemevents", "/System/Library/CoreServices/System Events.app"),
        ("com.apple.finder", nil),
    ]

    private(set) var states: [Item: State] = [:]
    private(set) var turnedOff: Set<Item> = []
    /// What the last prompt-free check found, as a chat's notice reads it:
    /// checked at launch, whenever the person comes back to the app (where
    /// they grant or revoke access, in System Settings) and again shortly
    /// after, whenever this page checks, and every few seconds while a chat
    /// could show a notice; never while a view draws.
    private(set) var sessionAccess = MacAccessStatus()
    /// Checks `sessionAccess` again later; the shared model only.
    @ObservationIgnored private var sessionRecheck: Task<Void, Never>?
    private let followsSessionAccess: Bool
    private(set) var settingUp: Item?
    /// "Allow all" is bringing up prompts.
    private(set) var allowingAll = false
    /// The permission last asked for from its own row, so only that row shows its hint.
    private(set) var requested: Item?
    private var returnedToApp = false
    private var leftApp = false
    @ObservationIgnored private var resignObserver: (any NSObjectProtocol)?
    private var requestedThisLaunch: Set<Item> = []
    private var returnedAfterRequest: Set<Item> = []
    private var automationTask: Task<Void, Never>?
    private var automationCheckedAt = Date.distantPast
    @ObservationIgnored private var activationObserver: (any NSObjectProtocol)?

    private let defaults: UserDefaults
    private let probe: @MainActor (UserDefaults) -> Probe
    private let automationProbe: @MainActor (_ ask: Bool) async -> AutomationResult?
    private let requestOverride: (@MainActor (Item) async -> Void)?
    private let pollInterval: Duration

    init(defaults: UserDefaults = .standard,
         probe: @escaping @MainActor (UserDefaults) -> Probe = MacAccessSetupModel.liveProbe,
         automationProbe: @escaping @MainActor (_ ask: Bool) async -> AutomationResult? = { await MacAccessSetupModel.automation(ask: $0) },
         request: (@MainActor (Item) async -> Void)? = nil,
         pollInterval: Duration = .seconds(1),
         observesActivation: Bool = false) {
        self.defaults = defaults
        self.probe = probe
        self.automationProbe = automationProbe
        self.requestOverride = request
        self.pollInterval = pollInterval
        let initial = probe(defaults)
        states = initial.states
        turnedOff = initial.turnedOff
        sessionAccess = MacAccessStatus(items: initial.states, appName: Self.appName)
        followsSessionAccess = observesActivation
        if observesActivation {
            activationObserver = NotificationCenter.default.addObserver(
                forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.appDidBecomeActive() }
            }
            resignObserver = NotificationCenter.default.addObserver(
                forName: NSApplication.didResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.appDidResignActive() }
            }
            recheckSessionAccess(afterReturn: false)
        }
    }

    /// Cheap, prompt-free checks plus the saved result of the check that needs an
    /// explicit action (Automation).
    static func current(defaults: UserDefaults = .standard) -> MacAccessStatus {
        var items = saved(defaults: defaults).items
        items[.fullDiskAccess] = fullDiskAccess()
        items[.accessibility] = AXIsProcessTrusted() ? .ready : .needsAttention
        items[.screenRecording] = CGPreflightScreenCaptureAccess() ? .ready : .needsAttention
        items[.microphone] = switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: .ready
        case .denied, .restricted: .needsAttention
        default: .unknown
        }
        return MacAccessStatus(items: items, appName: appName)
    }

    static func liveProbe(defaults: UserDefaults) -> Probe {
        let denied = [.denied, .restricted].contains(AVCaptureDevice.authorizationStatus(for: .audio))
        return Probe(states: current(defaults: defaults).items,
                     turnedOff: denied ? [.microphone] : [])
    }

    static var appName: String {
        MacAccessStatus.appName(
            displayName: Bundle.main.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String,
            bundleName: Bundle.main.object(forInfoDictionaryKey: "CFBundleName") as? String)
    }

    /// Full Disk Access has no query API. Reading a file only it unlocks is the
    /// supported signal; a missing file is inconclusive rather than a denial.
    nonisolated static func fullDiskAccess(probes: [URL] = fullDiskAccessProbes) -> State {
        var denied = false
        for url in probes {
            let descriptor = open(url.path, O_RDONLY)
            if descriptor >= 0 { close(descriptor); return .ready }
            if errno == EPERM || errno == EACCES { denied = true }
        }
        return denied ? .needsAttention : .unknown
    }

    nonisolated static var fullDiskAccessProbes: [URL] {
        let library = FileManager.default.homeDirectoryForCurrentUser.appending(path: "Library")
        return [library.appending(path: "Application Support/com.apple.TCC/TCC.db"),
                library.appending(path: "Safari/Bookmarks.plist"),
                URL(fileURLWithPath: "/Library/Application Support/com.apple.TCC/TCC.db")]
    }

    // MARK: - What the page shows

    nonisolated static func access(state: State, turnedOff: Bool, awaitingReopen: Bool) -> Access {
        if state == .ready { return .allowed }
        if awaitingReopen { return .needsReopen }
        return turnedOff ? .turnedOff : .notAllowed
    }

    func access(_ item: Item) -> Access {
        Self.access(state: states[item] ?? .unknown, turnedOff: turnedOff.contains(item),
                    awaitingReopen: returnedAfterRequest.contains(item))
    }

    /// Permissions not yet allowed, in setup order.
    var remaining: [Item] { Self.setupOrder.filter { access($0) != .allowed } }
    /// Remaining permissions that only reopening the app can finish.
    var awaitingReopen: [Item] { remaining.filter { access($0) == .needsReopen } }

    /// "All allowed", "2 to allow": the Settings landing summary.
    var summary: String {
        let count = remaining.count
        return count == 0 ? "All allowed" : "\(count) to allow"
    }

    // MARK: - Refreshing

    func refresh() {
        let observed = probe(defaults)
        sessionAccess = MacAccessStatus(items: observed.states, appName: Self.appName)
        recheckSessionAccess(afterReturn: false)
        update(observed.states)
        // The probe judges every denial except Automation's, which comes from its own check.
        setTurnedOff(turnedOff.intersection([.automation]).union(observed.turnedOff))
        guard automationTask == nil, Date().timeIntervalSince(automationCheckedAt) > 30 else { return }
        automationCheckedAt = Date()
        automationTask = Task { [weak self] in
            guard let self else { return }
            let result = await self.automationProbe(false)
            self.automationTask = nil
            if let result { self.record(automation: result) }
        }
    }

    /// The user came back to the app, typically from System Settings. A
    /// permission asked for this launch that still reads as off may only need
    /// the app to be reopened.
    func appDidResignActive() {
        leftApp = true
        // Checked again on the person's return, not while they are elsewhere.
        sessionRecheck?.cancel()
        sessionRecheck = nil
    }

    func appDidBecomeActive() {
        checkSessionAccess()
        recheckSessionAccess(afterReturn: true)
        // Only a return from System Settings counts, not a closing prompt from before it opened.
        if leftApp { returnedToApp = true }
        let pending = requestedThisLaunch.intersection(Self.reopenSensitive).filter { states[$0] != .ready }
        if !pending.isSubset(of: returnedAfterRequest) { returnedAfterRequest.formUnion(pending) }
    }

    // MARK: - Asking

    /// Grants an item that macOS lets the app request, or opens the System
    /// Settings pane for one it can only detect.
    func setUp(_ item: Item) async {
        requested = item
        guard settingUp == nil else { return }
        settingUp = item
        requestedThisLaunch.insert(item)
        defer { settingUp = nil }
        if let requestOverride { await requestOverride(item) } else { await liveRequest(item) }
        refresh()
    }

    private func liveRequest(_ item: Item) async {
        switch item {
        case .fullDiskAccess:
            // macOS has no request API and never lists an app here on its own:
            // the user adds it with + or by dragging it in, so show it in Finder too.
            openPrivacyPane("Privacy_AllFiles")
            NSWorkspace.shared.activateFileViewerSelecting([Bundle.main.bundleURL])
        case .accessibility:
            if !AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary) {
                openPrivacyPane("Privacy_Accessibility")
            }
        case .screenRecording:
            if !CGPreflightScreenCaptureAccess(), !CGRequestScreenCaptureAccess() {
                openPrivacyPane("Privacy_ScreenCapture")
            }
        case .automation:
            let result = await automationProbe(true)
            if let result { record(automation: result) }
            if result != .allowed { openPrivacyPane("Privacy_Automation") }
        case .microphone:
            switch AVCaptureDevice.authorizationStatus(for: .audio) {
            case .notDetermined: _ = await AVCaptureDevice.requestAccess(for: .audio)
            case .authorized: break
            default: openPrivacyPane("Privacy_Microphone")
            }
        }
    }

    // MARK: - Allow all

    /// One button: brings up each missing permission's prompt in turn, with no
    /// steps to manage. An in-app prompt moves on once answered; a System
    /// Settings switch moves on once it is switched on, or when the user comes
    /// back to the app.
    func allowAll() {
        guard !allowingAll, settingUp == nil else { return }
        let items = Self.setupOrder.filter { [.notAllowed, .turnedOff].contains(access($0)) }
        guard !items.isEmpty else { return }
        allowingAll = true
        Task { [weak self] in
            await self?.performAllowAll(items)
            self?.allowingAll = false
        }
    }

    private func performAllowAll(_ items: [Item]) async {
        for item in items where access(item) != .allowed {
            returnedToApp = false
            leftApp = false
            await setUp(item)
            // Microphone and Automation prompts return once answered.
            guard !item.asksInApp else { continue }
            while access(item) != .allowed, !returnedToApp {
                do { try await Task.sleep(for: pollInterval) } catch { return }
                refresh()
            }
        }
    }

    // MARK: - Reopening

    /// Quits and reopens this app so macOS applies Accessibility and Screen
    /// Recording changes. The relaunch waits for this process to exit.
    func reopenApp() {
        do { try WovenMatterLifecycleDelegate.relaunchAfterCurrentProcessExits() } catch { return }
        WovenMatterLifecycleDelegate.requestTerminationAfterUpdate()
    }

    // MARK: - Storage

    private func record(automation result: AutomationResult) {
        update([.automation: result == .allowed ? .ready : .needsAttention])
        setTurnedOff(result == .denied ? turnedOff.union([.automation]) : turnedOff.subtracting([.automation]))
    }

    private func setTurnedOff(_ value: Set<Item>) {
        let next = value.filter { states[$0] != .ready }
        if next != turnedOff { turnedOff = next }
    }

    private func update(_ changes: [Item: State]) {
        var next = states
        for (item, state) in changes where state != .unknown || next[item] == nil { next[item] = state }
        let granted = Set(next.filter { $0.value == .ready }.keys)
        if !returnedAfterRequest.isDisjoint(with: granted) { returnedAfterRequest.subtract(granted) }
        if let requested, granted.contains(requested) { self.requested = nil }
        guard next != states else { return }
        states = next
        let status = MacAccessStatus(items: next, appName: Self.appName)
        if let data = try? JSONEncoder().encode(status) { defaults.set(data, forKey: Self.storageKey) }
        // A recorded answer (Automation's) is part of what a chat's notice reads.
        checkSessionAccess()
        recheckSessionAccess(afterReturn: false)
    }

    private func checkSessionAccess() {
        // Set only when it changes: every chat reads it, kept ones too.
        let access = MacAccessStatus(items: probe(defaults).states, appName: Self.appName)
        if access != sessionAccess { sessionAccess = access }
    }

    /// Whether a chat on this Mac could show a notice now.
    private var sessionNoticeShows: Bool { sessionAccess.sessionNotice(computerUse: true) != nil }

    /// Checks again later, in place of any later check already planned: after
    /// a return to the app, about 1.5 and 5 seconds on (access granted in
    /// System Settings can take a moment to reach this app), and then, or
    /// at once otherwise, every few seconds while a chat could show a
    /// notice, so one granted or revoked without leaving the app is seen too.
    /// Only while the app is active: a return to it checks at once.
    private func recheckSessionAccess(afterReturn: Bool) {
        guard followsSessionAccess, afterReturn || NSApp?.isActive == true else { return }
        sessionRecheck?.cancel()
        sessionRecheck = nil
        guard afterReturn || sessionNoticeShows else { return }
        sessionRecheck = Task { [weak self] in
            for delay in afterReturn ? [Duration.milliseconds(1500), .milliseconds(3500)] : [] {
                do { try await Task.sleep(for: delay) } catch { return }
                guard let self else { return }
                self.checkSessionAccess()
            }
            while true {
                guard let self, self.sessionNoticeShows, NSApp?.isActive == true else { return }
                do { try await Task.sleep(for: Self.sessionRecheckInterval) } catch { return }
                self.checkSessionAccess()
            }
        }
    }

    private static let sessionRecheckInterval = Duration.seconds(4)

    private static func saved(defaults: UserDefaults) -> MacAccessStatus {
        defaults.data(forKey: storageKey).flatMap { try? JSONDecoder().decode(MacAccessStatus.self, from: $0) }
            ?? MacAccessStatus(appName: appName)
    }

    /// Apple Events consent per target app. Asking requires the target running;
    /// System Events is launched hidden, without activating it.
    static func automation(ask: Bool) async -> AutomationResult? {
        var results: [AutomationResult] = []
        for target in automationTargets {
            if ask, let path = target.path,
               NSRunningApplication.runningApplications(withBundleIdentifier: target.bundleID).isEmpty {
                let configuration = NSWorkspace.OpenConfiguration()
                configuration.activates = false; configuration.hides = true; configuration.addsToRecentItems = false
                _ = try? await NSWorkspace.shared.openApplication(at: URL(fileURLWithPath: path), configuration: configuration)
            }
            let bundleID = target.bundleID
            let status = await Task.detached(priority: .utility) { () -> OSStatus in
                let descriptor = NSAppleEventDescriptor(bundleIdentifier: bundleID)
                return AEDeterminePermissionToAutomateTarget(descriptor.aeDesc, AEEventClass(typeWildCard), AEEventID(typeWildCard), ask)
            }.value
            switch Int(status) {
            case Int(noErr): results.append(.allowed)
            case -1743: results.append(.denied) // errAEEventNotPermitted
            case -1744: results.append(.notAsked) // errAEEventWouldRequireUserConsent
            default: break // procNotFound: target not running, inconclusive
            }
        }
        if results.contains(.denied) { return .denied }
        if results.contains(.notAsked) { return .notAsked }
        return results.isEmpty ? nil : .allowed
    }

    private func openPrivacyPane(_ pane: String) {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?" + pane) {
            NSWorkspace.shared.open(url)
        }
    }
}

extension ApplicationModel {
    /// A clear message for a session on this Mac when this Mac is missing a
    /// permission the session needs.
    func macAccessNotice(for conversation: WorkspaceConversationRecord) -> String? {
        guard !conversation.isArchived, conversation.machineID == thisMachineID else { return nil }
        // The session's own choice only: one this Mac has not read yet asks for nothing more.
        let computerUse = agentTools.hasPolicy(for: conversation.id) && agentTools.policy(for: conversation.id).enabled.contains(.computer)
        return MacAccessSetupModel.shared.sessionAccess.sessionNotice(computerUse: computerUse)
    }
}
