import AppKit
import Observation
import Synchronization
import WovenProtocol
#if canImport(Sparkle)
import Sparkle
#endif

/// One updater per app, so closing Settings never cancels an update or loses it.
@MainActor @Observable
final class DesktopUpdater: NSObject {
    static let shared = DesktopUpdater()
    private(set) var canCheckForUpdates = false
    private(set) var errorMessage: String?
    private(set) var isInstalling = false
    private(set) var hasStagedUpdate = false
    /// Building the update from the installed app before Sparkle takes over,
    /// or waiting to check the plain feed after Sparkle failed it.
    private(set) var isAssembling = false
    /// Tells this Mac's server an updater step, with the release it is for,
    /// for its anonymous usage statistics. Returns once the server has sent it.
    @ObservationIgnored var report: ((AppEvent, String?) async -> Void)?
    @ObservationIgnored weak var workspaceAssets: WorkspaceAssetSession?
    @ObservationIgnored var prepareForUpdate: ((_ stop: Bool, _ confirmed: Bool) async throws -> Void)?
    @ObservationIgnored var onInstall: ((String) -> Void)?
    @ObservationIgnored var onAbort: (() -> Void)?
    private(set) var waitingMessage: String?
    private(set) var canInterrupt = false
    @ObservationIgnored private var confirmed = false
    @ObservationIgnored private var stoppedForInstall = false
    @ObservationIgnored private var browserDeclined = false
    @ObservationIgnored private var targetBuild: String?
    @ObservationIgnored private var targetRelease: String?
    private static let expectedBuild = "updater.expectedBuild"

    /// The release being installed, for a failure, which names none.
    @ObservationIgnored private var installingVersion: String?

    #if canImport(Sparkle)
    @ObservationIgnored private var controller: SPUStandardUpdaterController?
    @ObservationIgnored private var observation: NSKeyValueObservation?
    @ObservationIgnored private var pendingInstallHandler: (() -> Void)?
    /// An update another machine asked for: told once its download starts or why it can't.
    @ObservationIgnored private var unattended: CheckedContinuation<String?, Never>?
    /// The person's own automatic-download setting, put back after an unattended update.
    @ObservationIgnored private var ownAutomaticDownloads: Bool?
    /// Installs a downloaded unattended update and relaunches.
    @ObservationIgnored private var unattendedInstall: (() -> Void)?
    @ObservationIgnored private var installRequested = false
    /// The unattended request in progress, so its deadline ends only it.
    @ObservationIgnored private var unattendedRequest: UUID?
    /// The request the running background check was started for.
    @ObservationIgnored private var unattendedCheck: UUID?
    /// A check the person asked for whose assembled update failed in Sparkle,
    /// checked again with the plain feed once that cycle ends.
    @ObservationIgnored private var retryWithFeed = false
    /// The current cycle is a check the person asked for, offered an assembled update.
    @ObservationIgnored private var assembledCheck = false
    /// The current cycle downloads an assembled update another machine was
    /// told is downloading; if Sparkle fails it, the plain feed is checked in
    /// the background once that cycle ends, so the update still installs.
    @ObservationIgnored private var acknowledgedAssembled = false
    @ObservationIgnored private var retryUnattendedWithFeed = false
    /// The assembled update this check offers Sparkle (docs/DESKTOP_UPDATES.md).
    @ObservationIgnored private var assembled: (result: UpdateAssembly.Result, offer: UpdateAssembly.Offer)?
    #endif

    func start() {
        #if canImport(Sparkle)
        guard controller == nil, Bundle.main.bundleIdentifier == "wovenmatter.desktop" else { return }
        let controller = SPUStandardUpdaterController(
            startingUpdater: false, updaterDelegate: self, userDriverDelegate: nil)
        self.controller = controller
        observation = controller.updater.observe(\.canCheckForUpdates, options: [.initial, .new]) { [weak self] _, change in
            let enabled = change.newValue ?? false
            Task { @MainActor in self?.canCheckForUpdates = enabled }
        }
        controller.startUpdater()
        #endif
    }

    /// A matching local hello confirms the server as well as the UI.
    func serverReady() {
        let defaults = UserDefaults.standard
        guard let expected = defaults.string(forKey: Self.expectedBuild) else { return }
        defaults.removeObject(forKey: Self.expectedBuild)
        if expected != Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String {
            errorMessage = "The last Woven Matter update did not apply. Check for updates and try again."
        }
    }

    func interruptAndInstall() {
        guard canInterrupt else { return }
        canInterrupt = false
        confirmed = true
        #if canImport(Sparkle)
        if pendingInstallHandler == nil { WovenMatterLifecycleDelegate.requestTerminationAfterUpdate() }
        #endif
    }

    /// Sparkle also installs a staged update on an ordinary Quit, without
    /// necessarily asking to relaunch. That path needs the same final guard.
    func prepareToQuit() async -> Bool {
        #if canImport(Sparkle)
        guard hasStagedUpdate || isInstalling else { return true }
        if stoppedForInstall { return true }
        // A postponed Sparkle install owns the next termination request.
        // Let it resume that request instead of racing it with a second stop.
        if pendingInstallHandler != nil {
            if browserDeclined { browserDeclined = false }
            else if explainDelay() { interruptAndInstall() }
            return false
        }
        while !(await stopForInstall()) {
            guard explainDelay() else { return false }
            confirmed = true
        }
        if let targetRelease { onInstall?(targetRelease) }
        return true
        #else
        return true
        #endif
    }

    func cancelTermination(retrying: Bool = false) {
        if stoppedForInstall { ThisMachineServer.cancelUpdate() }
        workspaceAssets?.cancelPreparedRestart()
        stoppedForInstall = false
        browserDeclined = false
        confirmed = false
        UserDefaults.standard.removeObject(forKey: Self.expectedBuild)
        if !retrying { onAbort?() }
    }

    #if canImport(Sparkle)
    private func explainDelay() -> Bool {
        let alert = NSAlert()
        alert.messageText = "Woven Matter is preparing an update"
        alert.informativeText = waitingMessage ?? "The app will quit when the update is ready."
        let interruptible = canInterrupt
        alert.addButton(withTitle: interruptible ? "Cancel" : "OK")
        if interruptible {
            alert.informativeText += " Stopping work interrupts active agents and bots on this Mac."
            alert.addButton(withTitle: "Stop work and update").hasDestructiveAction = true
        }
        return alert.runModal() == .alertSecondButtonReturn
    }

    private func stopForInstall() async -> Bool {
        do {
            guard let prepareForUpdate, let workspaceAssets else { throw ClientError.notConnected }
            try await prepareForUpdate(false, confirmed)
            guard await workspaceAssets.shutdown(preparingForRestart: true) else {
                confirmed = false
                canInterrupt = false
                browserDeclined = true
                waitingMessage = "A browser tab cancelled the update. Quit again when ready."
                return false
            }
            browserDeclined = false
            try await prepareForUpdate(true, confirmed)
            stoppedForInstall = true
            canInterrupt = false
            waitingMessage = nil
            UserDefaults.standard.set(targetBuild, forKey: Self.expectedBuild)
            return true
        } catch {
            workspaceAssets?.cancelPreparedRestart()
            showDelay(error)
            return false
        }
    }

    private func showDelay(_ error: any Error) {
        let refusal = error as? ProtocolError
        waitingMessage = "Update waiting. " + (refusal?.message ?? error.localizedDescription)
        canInterrupt = refusal?.code == .busy
        confirmed = false
    }
    #endif

    func checkForUpdates() {
        errorMessage = nil
        #if canImport(Sparkle)
        check()
        #endif
    }

    /// Downloads and installs the newest release through Sparkle, which then
    /// relaunches the app; the relaunched app restarts this Mac's server on the
    /// new program. Nil when it started, else why it could not.
    func installUpdate() -> String? {
        #if canImport(Sparkle)
        guard controller != nil, canCheckForUpdates else {
            return "Only the installed Woven Matter app updates itself."
        }
        errorMessage = nil
        send(.updateCheckClicked, nil)
        check()
        return nil
        #else
        return "Only the installed Woven Matter app updates itself."
        #endif
    }

    /// Downloads and installs the newest release with no window or click, for
    /// an update another machine asked for. Returns once the download has
    /// started (nil), or why it could not; `installWhenReady` then lets it
    /// install and relaunch as soon as it is downloaded.
    func updateWithoutAsking() async -> String? {
        #if canImport(Sparkle)
        // The app may have been opened for this request, before its updater is ready.
        for _ in 0..<30 where controller == nil || !canCheckForUpdates {
            try? await Task.sleep(for: .milliseconds(500))
        }
        guard let controller, canCheckForUpdates, controller.updater.allowsAutomaticUpdates,
              !controller.updater.sessionInProgress, unattended == nil, ownAutomaticDownloads == nil,
              !isInstalling, !isAssembling else {
            return isInstalling ? nil : "Woven Matter can't update itself on this Mac right now."
        }
        errorMessage = nil
        isAssembling = true
        installRequested = false
        // A background check downloads and installs without asking only with
        // automatic downloads on, so they are on for this one check.
        ownAutomaticDownloads = controller.updater.automaticallyDownloadsUpdates
        controller.updater.automaticallyDownloadsUpdates = true
        let request = UUID()
        unattendedRequest = request
        // One deadline for assembling and starting the download.
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(75))
            guard let self, self.unattendedRequest == request else { return }
            self.restoreAutomaticDownloads()
            self.endUnattended("Woven Matter didn't start downloading the update in time. Try again.")
        }
        return await withCheckedContinuation { continuation in
            unattended = continuation
            Task {
                await assemble(within: .seconds(30))
                // A request that already timed out starts nothing.
                guard unattendedRequest == request else { return discardAssembled() }
                unattendedCheck = request
                controller.updater.checkForUpdatesInBackground()
            }
        }
        #else
        return "Only the installed Woven Matter app updates itself."
        #endif
    }

    /// Lets an unattended update install and relaunch once it is downloaded.
    func installWhenReady() {
        #if canImport(Sparkle)
        installRequested = true
        if let install = unattendedInstall {
            unattendedInstall = nil
            install()
        }
        #endif
    }

    #if canImport(Sparkle)
    /// A check the person asked for. An update already on screen comes forward
    /// with the offer it was made from; otherwise a new one is assembled first.
    private func check() {
        guard let controller, !isAssembling else { return }
        guard !controller.updater.sessionInProgress else { return controller.checkForUpdates(nil) }
        installRequested = false
        isAssembling = true
        Task {
            await assemble(within: .seconds(300))
            assembledCheck = assembled != nil
            controller.checkForUpdates(nil)
        }
    }

    /// Builds the newest release's update from the installed app and the
    /// pieces it lacks, when that downloads clearly less than the disk image.
    /// Any failure, or passing `limit`, leaves the check to the plain feed.
    private func assemble(within limit: Duration) async {
        isAssembling = true
        defer { isAssembling = false }
        discardAssembled()
        guard !hasStagedUpdate else { return }
        let bundle = Bundle.main
        guard let feed = (bundle.object(forInfoDictionaryKey: "SUFeedURL") as? String).flatMap(URL.init(string:)),
              let key = bundle.object(forInfoDictionaryKey: "SUPublicEDKey") as? String,
              let installed = (bundle.object(forInfoDictionaryKey: "CFBundleVersion") as? String).flatMap(Int.init),
              let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first else { return }
        // Each attempt has its own folder, so one abandoned at its deadline
        // can only clear up after itself.
        let parent = caches.appending(path: "\(bundle.bundleIdentifier ?? "wovenmatter.desktop")/Assembled update")
        try? FileManager.default.removeItem(at: parent)
        let folder = parent.appending(path: UUID().uuidString)
        let app = bundle.bundleURL
        let work = Task.detached(priority: .userInitiated) { () -> (UpdateAssembly.Result, UpdateAssembly.Offer)? in
            do {
                let request = URLRequest(url: feed.deletingLastPathComponent().appending(path: UpdateAssembly.indexName),
                                         cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 30)
                let (bytes, response) = try await URLSession.shared.bytes(for: request)
                guard (response as? HTTPURLResponse)?.statusCode == 200 else { bytes.task.cancel(); return nil }
                // The index is under a kilobyte; anything much larger is refused unread.
                var data = Data()
                for try await byte in bytes {
                    guard data.count < 64 << 10 else { bytes.task.cancel(); return nil }
                    data.append(byte)
                }
                let index = try UpdateAssembly.signedIndex(data, publicKey: key)
                guard index.build > installed else { return nil }
                // The archive, Sparkle's copy of it and the unpacked app.
                let free = try caches.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
                    .volumeAvailableCapacityForImportantUsage ?? 0
                guard free > Int64(index.archive.length) * 3 else { return nil }
                guard let result = try await UpdateAssembly.assemble(
                    index, installed: app, source: UpdateAssembly.Web(), into: folder,
                    worthIt: { $0 * 100 < index.full * 85 }) else { return nil }
                try Task.checkCancellation()
                return (result, try await UpdateAssembly.Offer.start(result))
            } catch {
                try? FileManager.default.removeItem(at: folder)
                return nil
            }
        }
        // The deadline ends the wait; work still running then is cancelled
        // and discards whatever it finishes.
        let offered: (UpdateAssembly.Result, UpdateAssembly.Offer)? = await withCheckedContinuation { continuation in
            let pending = Mutex<CheckedContinuation<(UpdateAssembly.Result, UpdateAssembly.Offer)?, Never>?>(continuation)
            Task.detached {
                let value = await work.value
                if let waiting = pending.withLock({ $0.take() }) { return waiting.resume(returning: value) }
                value?.1.stop()
                try? FileManager.default.removeItem(at: folder)
            }
            Task.detached {
                try? await Task.sleep(for: limit)
                work.cancel()
                pending.withLock { $0.take() }?.resume(returning: nil)
            }
        }
        assembled = offered
    }

    private func discardAssembled() {
        guard let (result, offer) = assembled else { return }
        assembled = nil
        offer.stop()
        try? FileManager.default.removeItem(at: result.archive.deletingLastPathComponent())
    }

    private func endUnattended(_ failure: String?) {
        unattendedRequest = nil
        unattended?.resume(returning: failure)
        unattended = nil
    }

    /// Checks the plain feed once Sparkle's installer, which may have failed
    /// the assembled update, has exited: a check before then tries to resume
    /// it and fails. Until then the update counts as in progress, so no other
    /// check or request starts in between.
    private func checkPlainFeed(inBackground: Bool) {
        isAssembling = true
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(3))
            guard let self else { return }
            self.isAssembling = false
            guard let controller = self.controller, !controller.updater.sessionInProgress else {
                // Only the unattended retry holds the automatic-download setting.
                return inBackground ? self.restoreAutomaticDownloads() : ()
            }
            if inBackground { controller.updater.checkForUpdatesInBackground() } else { controller.checkForUpdates(nil) }
        }
    }

    private func restoreAutomaticDownloads() {
        guard let own = ownAutomaticDownloads else { return }
        ownAutomaticDownloads = nil
        controller?.updater.automaticallyDownloadsUpdates = own
    }
    #endif

    private func send(_ event: AppEvent, _ version: String?) {
        guard let report else { return }
        Task { await report(event, version) }
    }

    /// Reports an updater step and returns once it has gone, or after
    /// `limit`, whichever is first.
    private func sendBeforeQuitting(_ event: AppEvent, _ version: String?, limit: Duration) async {
        guard let report else { return }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let once = Mutex<CheckedContinuation<Void, Never>?>(continuation)
            Task { await report(event, version); once.withLock { $0.take() }?.resume() }
            Task { try? await Task.sleep(for: limit); once.withLock { $0.take() }?.resume() }
        }
    }
}

#if canImport(Sparkle)
extension DesktopUpdater: SPUUpdaterDelegate {
    func feedURLString(for updater: SPUUpdater) -> String? {
        assembled?.offer.feed.absoluteString
    }

    /// A check another machine asked for that passed its deadline, and so was
    /// reported as failed, downloads and installs nothing.
    func updater(_ updater: SPUUpdater, shouldProceedWithUpdate updateItem: SUAppcastItem,
                 updateCheck: SPUUpdateCheck) throws {
        guard let check = unattendedCheck, check != unattendedRequest else { return }
        throw NSError(domain: SUSparkleErrorDomain, code: Int(SUError.installationCanceledError.rawValue))
    }

    func updater(_ updater: SPUUpdater, willDownloadUpdate item: SUAppcastItem, with request: NSMutableURLRequest) {
        send(.updateDownloadStarted, item.displayVersionString)
        if unattended != nil, assembled != nil { acknowledgedAssembled = true }
        endUnattended(nil)
    }

    /// A background check's update is downloaded and would install at quit. One
    /// another machine asked for installs now and relaunches.
    func updater(_ updater: SPUUpdater, willInstallUpdateOnQuit item: SUAppcastItem,
                 immediateInstallationBlock immediateInstallHandler: @escaping () -> Void) -> Bool {
        // Downloaded and verified: a later failure is the installation's, which the plain feed would not fix.
        acknowledgedAssembled = false
        guard ownAutomaticDownloads != nil else { return false }
        restoreAutomaticDownloads()
        endUnattended(nil)
        // Installing asks `shouldPostponeRelaunchForUpdate`, which reports it.
        if installRequested { immediateInstallHandler() } else { unattendedInstall = immediateInstallHandler }
        return true
    }

    func updater(_ updater: SPUUpdater, didDownloadUpdate item: SUAppcastItem) {
        discardAssembled()
        send(.updateDownloadCompleted, item.displayVersionString)
    }

    func updater(_ updater: SPUUpdater, failedToDownloadUpdate item: SUAppcastItem, error: any Error) {
        send(.updateDownloadFailed, item.displayVersionString)
    }

    func updater(_ updater: SPUUpdater, shouldPostponeRelaunchForUpdate item: SUAppcastItem, untilInvokingBlock installHandler: @escaping () -> Void) -> Bool {
        pendingInstallHandler = installHandler
        installingVersion = item.displayVersionString
        targetBuild = item.versionString
        Task {
            // An agent, transfer or installation can start during the download.
            // Wait without holding any server resource or interrupting work.
            while pendingInstallHandler != nil {
                if browserDeclined {
                    try? await Task.sleep(for: .seconds(1))
                    continue
                }
                do {
                    guard let prepareForUpdate else { throw ClientError.notConnected }
                    try await prepareForUpdate(false, confirmed)
                    guard pendingInstallHandler != nil else { return }
                    await sendBeforeQuitting(.updateInstallStarted, item.displayVersionString, limit: .seconds(3))
                    guard pendingInstallHandler != nil else { return }
                    if await stopForInstall() { break }
                } catch { showDelay(error) }
                try? await Task.sleep(for: .seconds(3))
            }
            // Enter installation outside the Swift task/main dispatch queue, so
            // AppKit's deferred termination can perform main-actor cleanup.
            RunLoop.main.perform(inModes: [.common]) {
                MainActor.assumeIsolated {
                    guard let handler = self.pendingInstallHandler, let version = self.installingVersion else {
                        return self.cancelTermination()
                    }
                    self.pendingInstallHandler = nil
                    self.onInstall?(version)
                    handler()
                }
            }
        }
        return true
    }

    /// A check another machine asked for that ended without a download says why.
    func updater(_ updater: SPUUpdater, didFinishUpdateCycleFor updateCheck: SPUUpdateCheck, error: (any Error)?) {
        discardAssembled()
        assembledCheck = false
        unattendedCheck = nil
        acknowledgedAssembled = false
        if retryWithFeed || retryUnattendedWithFeed {
            let inBackground = retryUnattendedWithFeed
            retryWithFeed = false
            retryUnattendedWithFeed = false
            errorMessage = nil
            return checkPlainFeed(inBackground: inBackground)
        }
        // Also a cycle Sparkle ended without asking to install, such as one
        // that needs the person's authorization.
        restoreAutomaticDownloads()
        if !stoppedForInstall && pendingInstallHandler == nil { onAbort?() }
        guard unattended != nil else { return }
        endUnattended(error?.localizedDescription ?? "Woven Matter found no update to download on this Mac.")
    }

    func updater(_ updater: SPUUpdater, didExtractUpdate item: SUAppcastItem) {
        targetBuild = item.versionString
        targetRelease = item.displayVersionString
        hasStagedUpdate = true
    }

    func updater(_ updater: SPUUpdater, willInstallUpdate item: SUAppcastItem) {
        targetBuild = item.versionString
        targetRelease = item.displayVersionString
        isInstalling = true
    }

    func updater(_ updater: SPUUpdater, didAbortWithError error: any Error) {
        discardAssembled()
        let failure = error as NSError
        let expected = failure.domain == SUSparkleErrorDomain &&
            [Int(SUError.noUpdateError.rawValue), Int(SUError.installationCanceledError.rawValue)].contains(failure.code)
        // Automatic downloads stay on for the retry, which installs as asked.
        retryUnattendedWithFeed = acknowledgedAssembled && !expected
        if !retryUnattendedWithFeed { restoreAutomaticDownloads() }
        endUnattended(failure.domain == SUSparkleErrorDomain && failure.code == Int(SUError.noUpdateError.rawValue)
            ? "Woven Matter is already up to date on this Mac." : error.localizedDescription)
        unattendedInstall = nil
        pendingInstallHandler = nil
        retryWithFeed = assembledCheck && !expected
        cancelTermination(retrying: retryWithFeed || retryUnattendedWithFeed)
        targetBuild = nil
        targetRelease = nil
        waitingMessage = nil
        canInterrupt = false
        isInstalling = false
        hasStagedUpdate = false
        errorMessage = expected ? nil : error.localizedDescription
        // From the moment the person chose to install, the server waits to
        // hear how it ended; only a relaunch on the new release says nothing.
        if let version = installingVersion {
            send(expected ? .updateInstallCancelled : .updateInstallFailed, version)
        }
        installingVersion = nil
    }
}
#endif
