import SwiftUI
import WebKit

/// What an App's page may ask of the person. Each is theirs to answer over the
/// App itself: the page's own alert, confirm and prompt, a file for the page to
/// read, and a file the page made to save where they choose. One at a time, and
/// only while the App shows. A page that keeps asking can be told to stop until
/// its App reloads, and stops by itself once the person has turned down three
/// file panels in a row.
@MainActor final class AppPagePanels: NSObject, WKUIDelegate, WKDownloadDelegate {
    private var silenced = false
    private var asking = false
    private var declined = 0
    /// Dialogs shown since the App loaded.
    private var asked = 0
    /// The files being saved, by download.
    private var destinations: [ObjectIdentifier: URL] = [:]

    func reset() {
        silenced = false
        declined = 0
        asked = 0
    }

    /// Counts a file panel the person answered; the third turned down in a row silences the page.
    private func answered(_ accepted: Bool) {
        declined = accepted ? 0 : declined + 1
        if declined >= 3 { silenced = true }
    }

    /// Runs `show` when the page may ask now; nil when it may not.
    private func ask<Answer>(_ show: () async -> Answer?) async -> Answer? {
        guard !silenced, !asking else { return nil }
        asking = true
        defer { asking = false }
        return await show()
    }

    private static let title = "This App says"
    private static let stop = "Don’t show more from this App"

    // MARK: Dialogs

    func webView(_ webView: WKWebView, runJavaScriptAlertPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo) async {
        _ = await dialog(webView, message, cancels: false)
    }

    func webView(_ webView: WKWebView, runJavaScriptConfirmPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo) async -> Bool {
        await dialog(webView, message) != nil
    }

    func webView(_ webView: WKWebView, runJavaScriptTextInputPanelWithPrompt prompt: String, defaultText: String?,
                 initiatedByFrame frame: WKFrameInfo) async -> String? {
        await dialog(webView, prompt, text: defaultText ?? "")
    }

    /// No page gets the camera or the microphone.
    func webView(_ webView: WKWebView, decideMediaCapturePermissionsFor origin: WKSecurityOrigin,
                 initiatedBy frame: WKFrameInfo, type: WKMediaCaptureType) async -> WKPermissionDecision { .deny }

    /// What the person typed, empty without a field, or nil when they cancel or the page may not ask.
    private func dialog(_ webView: WKWebView, _ message: String, cancels: Bool = true, text: String? = nil) async -> String? {
        await ask {
            asked += 1
            return await present(webView, String(message.prefix(4_000)), cancels: cancels, text: text)
        }
    }

    private static func fileName(_ suggested: String) -> String {
        let name = suggested.components(separatedBy: CharacterSet(charactersIn: "/:\u{0}")).joined(separator: "-")
        return name.trimmingCharacters(in: CharacterSet(charactersIn: ". ")).isEmpty ? "Download" : String(name.prefix(200))
    }

    #if os(macOS)
    private func present(_ webView: WKWebView, _ message: String, cancels: Bool, text: String?) async -> String? {
        guard let window = webView.window else { return nil }
        let alert = NSAlert()
        alert.messageText = Self.title
        alert.informativeText = message
        alert.addButton(withTitle: "OK")
        if cancels { alert.addButton(withTitle: "Cancel") }
        alert.showsSuppressionButton = true
        alert.suppressionButton?.title = Self.stop
        let field = text.map { NSTextField(string: $0) }
        if let field {
            field.frame = NSRect(x: 0, y: 0, width: 280, height: 24)
            alert.accessoryView = field
            alert.window.initialFirstResponder = field
        }
        let response = await alert.beginSheetModal(for: window)
        if alert.suppressionButton?.state == .on { silenced = true }
        return response == .alertFirstButtonReturn ? field?.stringValue ?? "" : nil
    }

    // MARK: Files

    /// Only the files the person picks reach the page, and only as the page's to read.
    func webView(_ webView: WKWebView, runOpenPanelWith parameters: WKOpenPanelParameters,
                 initiatedByFrame frame: WKFrameInfo) async -> [URL]? {
        await ask {
            guard let window = webView.window else { return nil }
            let panel = NSOpenPanel()
            panel.allowsMultipleSelection = parameters.allowsMultipleSelection
            panel.canChooseDirectories = parameters.allowsDirectories
            panel.canChooseFiles = true
            panel.message = "This App can read what you choose."
            let response = await panel.beginSheetModal(for: window)
            answered(response == .OK)
            return response == .OK ? panel.urls : nil
        }
    }

    /// A file the page made is saved only where the person chooses.
    func download(_ download: WKDownload, decideDestinationUsing response: URLResponse,
                  suggestedFilename: String) async -> URL? {
        await ask {
            guard let window = download.webView?.window else { return nil }
            let panel = NSSavePanel()
            panel.nameFieldStringValue = Self.fileName(suggestedFilename)
            panel.message = "Save the file this App made."
            let chosen = await panel.beginSheetModal(for: window)
            answered(chosen == .OK)
            guard chosen == .OK, let url = panel.url else { return nil }
            // The panel asked before replacing a file; a download needs the place empty.
            if FileManager.default.fileExists(atPath: url.path) {
                guard (try? FileManager.default.trashItem(at: url, resultingItemURL: nil)) != nil else { return nil }
            }
            destinations[ObjectIdentifier(download)] = url
            return url
        }
    }

    /// The saved file is marked as downloaded, as a browser marks one, so the
    /// Mac checks it before it is opened as an app or a script.
    func downloadDidFinish(_ download: WKDownload) {
        guard var url = destinations.removeValue(forKey: ObjectIdentifier(download)) else { return }
        var values = URLResourceValues()
        values.quarantineProperties = [kLSQuarantineTypeKey as String: kLSQuarantineTypeWebDownload as String,
                                       kLSQuarantineAgentNameKey as String: "Woven Matter"]
        try? url.setResourceValues(values)
    }

    func download(_ download: WKDownload, didFailWithError error: any Error, resumeData: Data?) {
        destinations[ObjectIdentifier(download)] = nil
    }
    #else
    // WebKit shows its own menu for a file input here (photos, the camera and
    // Files), and only what the person picks reaches the page.

    /// The controller to present over: the App's own, while nothing covers it.
    private static func presenter(_ webView: WKWebView?) -> UIViewController? {
        guard let root = webView?.window?.rootViewController, root.presentedViewController == nil else { return nil }
        return root
    }

    /// Answers once, and with nil when what it waits for goes away unanswered.
    private final class Reply<Answer: Sendable> {
        private var continuation: CheckedContinuation<Answer?, Never>?
        init(_ continuation: CheckedContinuation<Answer?, Never>) { self.continuation = continuation }
        func callAsFunction(_ answer: Answer?) {
            continuation?.resume(returning: answer)
            continuation = nil
        }
        deinit { continuation?.resume(returning: nil) }
    }

    private func present(_ webView: WKWebView, _ message: String, cancels: Bool, text: String?) async -> String? {
        guard let presenter = Self.presenter(webView) else { return nil }
        return await withCheckedContinuation { continuation in
            let reply = Reply(continuation)
            let alert = UIAlertController(title: Self.title, message: message, preferredStyle: .alert)
            if let text { alert.addTextField { $0.text = text } }
            if cancels { alert.addAction(UIAlertAction(title: "Cancel", style: .cancel) { _ in reply(nil) }) }
            let accept = UIAlertAction(title: "OK", style: .default) { [weak alert] _ in reply(alert?.textFields?.first?.text ?? "") }
            alert.addAction(accept)
            alert.preferredAction = accept
            // An alert here has no checkbox, so a page that asks again offers the way out as a button.
            if asked > 1 {
                alert.addAction(UIAlertAction(title: Self.stop, style: .destructive) { [weak self] _ in
                    self?.silenced = true
                    reply(nil)
                })
            }
            presenter.present(alert, animated: true)
        }
    }

    // MARK: Files

    /// A file the page made is kept in a folder of its own only until the
    /// person has saved or shared it, or turned it down.
    func download(_ download: WKDownload, decideDestinationUsing response: URLResponse,
                  suggestedFilename: String) async -> URL? {
        guard !silenced, !asking, destinations.isEmpty, Self.presenter(download.webView) != nil else { return nil }
        let folder = FileManager.default.temporaryDirectory.appending(path: "app-file-\(UUID().uuidString)", directoryHint: .isDirectory)
        guard (try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)) != nil else { return nil }
        let url = folder.appending(path: Self.fileName(suggestedFilename))
        destinations[ObjectIdentifier(download)] = url
        return url
    }

    func downloadDidFinish(_ download: WKDownload) {
        guard let url = destinations.removeValue(forKey: ObjectIdentifier(download)) else { return }
        let webView = download.webView
        Task {
            _ = await ask { await share(url, from: webView) }
            try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
        }
    }

    func download(_ download: WKDownload, didFailWithError error: any Error, resumeData: Data?) {
        guard let url = destinations.removeValue(forKey: ObjectIdentifier(download)) else { return }
        try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
    }

    /// Offers the file in the share sheet, which saves it to Files or sends it on.
    private func share(_ url: URL, from webView: WKWebView?) async -> Bool? {
        guard let webView, let presenter = Self.presenter(webView) else { return nil }
        let accepted: Bool? = await withCheckedContinuation { continuation in
            let reply = Reply(continuation)
            let sheet = UIActivityViewController(activityItems: [url], applicationActivities: nil)
            sheet.completionWithItemsHandler = { activity, completed, _, _ in
                // Backing out of one choice returns to the sheet; only leaving it answers.
                if completed || activity == nil { reply(completed) }
            }
            // An iPad shows it as a popover, which needs somewhere to point.
            sheet.popoverPresentationController?.sourceView = webView
            sheet.popoverPresentationController?.sourceRect = CGRect(x: webView.bounds.midX, y: webView.bounds.midY, width: 1, height: 1)
            sheet.popoverPresentationController?.permittedArrowDirections = []
            presenter.present(sheet, animated: true)
        }
        answered(accepted == true)
        return accepted
    }
    #endif
}
