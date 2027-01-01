import AppKit
import QuickLookUI
import SwiftUI

typealias DocumentPreview = @MainActor (URL, String?) -> Void
/// Call at click time, before fetching a file or starting a task. The returned
/// action belongs to that chat even if the window or panel switches meanwhile.
typealias CaptureDocumentPreview = @MainActor (DocumentPreviewSource) -> DocumentPreview

/// A panel can still show the previous chat while another loads, or a channel's
/// main chat and thread together. Use the pane the file was clicked in.
enum DocumentPreviewSource: Equatable {
    case workspace
    case chat(ChatPanelID, String?)
    case channel(ChatPanelID, panel: ChannelTarget, pane: ChannelTarget)
}

/// Frequently redrawn transcripts read the stable panel box, not a closure.
struct PanelPreviewAction: DynamicProperty {
    @Environment(\.chatPanelWindowActions) private var window
    @Environment(\.documentPreviewSource) private var source

    @MainActor func callAsFunction() -> DocumentPreview? { window?.captureDocumentPreview?(source) }
}

struct DocumentPreviewAction: DynamicProperty {
    @Environment(\.captureDocumentPreview) private var capture
    @Environment(\.documentPreviewSource) private var source

    @MainActor func callAsFunction() -> DocumentPreview? { capture?(source) }
}

private struct CaptureDocumentPreviewKey: EnvironmentKey {
    static let defaultValue: CaptureDocumentPreview? = nil
}

extension EnvironmentValues {
    @Entry var documentPreviewSource: DocumentPreviewSource = .workspace
    /// The containing workspace owns navigation; file services own URL preparation.
    var captureDocumentPreview: CaptureDocumentPreview? {
        get { self[CaptureDocumentPreviewKey.self] }
        set { self[CaptureDocumentPreviewKey.self] = newValue }
    }
}

struct DocumentPane: View {
    let url: URL
    @Environment(\.wovenTheme) private var theme
    @State private var available = true
    @State private var error: String?

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 4) {
                Text(url.lastPathComponent)
                    .font(.system(size: 12)).lineLimit(1).truncationMode(.middle)
                    .help("Read-only preview of \(url.lastPathComponent)")
                Spacer(minLength: 4)
                control("Reveal in Finder", symbol: "folder") {
                    NSWorkspace.shared.activateFileViewerSelecting([url])
                }.disabled(!available)
                control(DocumentExternalApplication.openTitle(for: url), symbol: "arrow.up.forward.square") {
                    if !NSWorkspace.shared.open(url) { error = "No application could open this file." }
                }.disabled(!available)
            }
            .padding(.horizontal, 10)
            .frame(height: WovenMetrics.assetToolbarControlHeight)
            .padding(.vertical, WovenMetrics.assetToolbarVerticalPadding)
            Rectangle().fill(theme.palette.border).frame(height: 1)
            if available {
                DocumentQuickLookView(url: url).id(url)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .accessibilityLabel("Preview of \(url.lastPathComponent)")
            } else {
                ContentUnavailableView("File unavailable", systemImage: "doc",
                    description: Text("Open this item again from the conversation or Library to prepare a new preview."))
            }
        }
        .background(theme.palette.workspace)
        .task(id: url) { available = FileManager.default.isReadableFile(atPath: url.path) }
        .alert("Could not open file", isPresented: Binding(
            get: { error != nil }, set: { if !$0 { error = nil } }
        )) { Button("OK") { error = nil } } message: { Text(error ?? "") }
    }

    private func control(_ title: String, symbol: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol).font(.system(size: 12))
                .frame(width: WovenMetrics.assetToolbarControlWidth,
                       height: WovenMetrics.assetToolbarControlHeight)
        }.buttonStyle(WovenIconButtonStyle()).help(title).accessibilityLabel(title)
    }
}

/// Quick Look loads asynchronously and supplies its own fallback for unsupported formats.
/// Each mounted view owns one preview; teardown releases its file and rendering resources.
struct DocumentQuickLookView: NSViewRepresentable {
    let url: URL

    func makeNSView(context: Context) -> QLPreviewView {
        let view = QLPreviewView(frame: .zero, style: .normal)!
        view.autostarts = false
        view.shouldCloseWithWindow = false
        view.previewItem = url as NSURL
        return view
    }

    func updateNSView(_ view: QLPreviewView, context: Context) {
        if view.previewItem?.previewItemURL != url { view.previewItem = url as NSURL }
    }

    static func dismantleNSView(_ view: QLPreviewView, coordinator: ()) {
        view.close()
    }
}

/// Use Launch Services so the label names the same app that a normal file open uses.
@MainActor
enum DocumentExternalApplication {
    static func openTitle(for file: URL) -> String {
        guard let application = NSWorkspace.shared.urlForApplication(toOpen: file) else {
            return "Open in Another App…"
        }
        let name = FileManager.default.displayName(atPath: application.path)
        let displayName = (name as NSString).pathExtension.lowercased() == "app"
            ? (name as NSString).deletingPathExtension : name
        return "Open in " + displayName
    }

    /// The same title for a file chip, downloaded or not. A transcript asks
    /// for every chip each time it draws one, and Launch Services takes
    /// milliseconds to answer, so each title is kept for a while: a default
    /// app changed meanwhile shows within half a minute. A file on this Mac
    /// keeps its own, since it can have an app of its own; a name alone is
    /// kept by its extension.
    static func openTitle(forFileNamed file: URL) -> String {
        let key = FileManager.default.fileExists(atPath: file.path)
            ? "file:" + file.path : file.pathExtension.lowercased()
        guard !key.isEmpty else { return openTitle(for: file) }
        let now = Date()
        if let kept = titles[key], now.timeIntervalSince(kept.since) < titleLifetime { return kept.title }
        if titles.count >= titlesKept { titles.removeAll() }
        let title = openTitle(for: file)
        titles[key] = (title, now)
        return title
    }

    private static var titles: [String: (title: String, since: Date)] = [:]
    private static let titleLifetime: TimeInterval = 30
    private static let titlesKept = 256
}
