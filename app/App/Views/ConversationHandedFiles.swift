import AppKit
import SwiftUI
import UniformTypeIdentifiers
import WovenProtocol

/// The files an agent handed back with `send_file`: attachments on its
/// message, in the content store by digest, fetched through this Mac's server
/// from whichever machine holds them, so they open on every Mac. Images show
/// as pictures, other files as chips.
struct ConversationHandedFiles: View {
    let files: [Attachment]

    /// Images show as pictures; every other file as a chip.
    static func isPicture(_ file: Attachment) -> Bool { file.mimeType.hasPrefix("image/") }

    static func pictures(_ files: [Attachment]) -> [Attachment] { files.filter(isPicture) }
    static func documents(_ files: [Attachment]) -> [Attachment] { files.filter { !isPicture($0) } }

    /// One chip per file that is not a picture.
    static func chips(_ files: [Attachment]) -> some View {
        ForEach(documents(files), id: \.digest) { ConversationHandedFileChip(file: $0) }
    }

    /// Where a message has no action row (channel chats): pictures,
    /// then a wrapping row of chips.
    var body: some View {
        VStack(alignment: .leading, spacing: ConversationMetrics.labelGap) {
            if !Self.pictures(files).isEmpty {
                ConversationAttachmentImages(images: Self.pictures(files), alignment: .leading)
                    .frame(maxWidth: ConversationMetrics.column, alignment: .leading)
            }
            if !Self.documents(files).isEmpty {
                FlowLayout(horizontalSpacing: ConversationMetrics.rowGap, verticalSpacing: ConversationMetrics.rowGap) {
                    Self.chips(files)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// One file an agent handed back, as a chip: preview, save, open in its
/// own app, reveal, and drag out. Fetched by digest the first time.
struct ConversationHandedFileChip: View {
    /// A chip never takes more than this; its name truncates in the middle.
    private static let maximumNameWidth: CGFloat = 240
    private var capturePreview = DocumentPreviewAction()
    @Environment(\.workspaceApplicationModel) private var model
    @Environment(\.wovenTheme) private var theme
    let file: Attachment
    @State private var url: URL?
    @State private var error: String?
    @State private var loading = false

    var body: some View {
        VStack(alignment: .leading, spacing: ConversationMetrics.tight) {
            HStack(spacing: ConversationMetrics.hair) {
                Button { preview() } label: {
                    Label(file.name, systemImage: ConversationHandedFiles.isPicture(file) ? "photo" : "doc.richtext")
                        .font(.system(size: 12, weight: .medium)).lineLimit(1).truncationMode(.middle)
                        .foregroundStyle(WovenPalette.foreground)
                        .frame(maxWidth: Self.maximumNameWidth, alignment: .leading)
                        .padding(.leading, ConversationMetrics.labelGap + ConversationMetrics.hair)
                        // The reply's action row height, so Copy and the chips share one line.
                        .frame(height: ConversationMetrics.actionRowHeight)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("Preview \(file.name) (\(ByteCountFormatter.string(fromByteCount: file.size, countStyle: .file))). "
                      + "Drag to copy the file.")
                .accessibilityLabel("Preview \(file.name)")
                .onDrag { dragProvider() }
                Button { perform { await save($0) } } label: {
                    Image(systemName: "arrow.down.to.line")
                        .frame(width: ConversationMetrics.actionRowHeight, height: ConversationMetrics.actionRowHeight)
                        .contentShape(Rectangle())
                }
                    .buttonStyle(WovenIconButtonStyle())
                    .help("Save \(file.name)…")
                    .accessibilityLabel("Save \(file.name)")
                Menu {
                    Button("Save As…") { perform { await save($0) } }
                    Button(openTitle) {
                        perform {
                            if !NSWorkspace.shared.open($0) { error = "No application could open this file." }
                        }
                    }
                    Button("Reveal in Finder") { perform { NSWorkspace.shared.activateFileViewerSelecting([$0]) } }
                } label: { Image(systemName: "ellipsis") }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                .accessibilityLabel("File actions for \(file.name)")
                if loading { ProgressView().controlSize(.small) }
            }
            .padding(.trailing, ConversationMetrics.hair)
            .background(theme.palette.themeSoft.opacity(0.5),
                        in: RoundedRectangle(cornerRadius: WovenMetrics.controlRadius, style: .continuous))
            .disabled(loading)
            if let error { Text(error).font(.caption).foregroundStyle(WovenPalette.mutedForeground) }
        }
    }

    private func preview() {
        let openPreview = capturePreview()
        perform { url in
            if let openPreview { openPreview(url, "content:" + file.digest) } else { NSWorkspace.shared.open(url) }
        }
    }

    /// The app the file opens in: the downloaded file's own, or until then
    /// the one for its name's extension.
    private var openTitle: String {
        DocumentExternalApplication.openTitle(forFileNamed: applicationLookupURL)
    }

    // Launch Services can identify the associated app from the filename without
    // downloading or reading the attachment. This URL is never opened.
    private var applicationLookupURL: URL {
        url ?? URL(fileURLWithPath: "/" + file.name)
    }

    private func perform(_ action: @escaping @MainActor (URL) async -> Void) {
        Task {
            do { await action(try await preparedURL()) }
            catch is CancellationError { }
            catch { self.error = error.localizedDescription }
        }
    }

    /// The file on this Mac, fetched by its digest the first time.
    private func preparedURL() async throws -> URL {
        if let url, FileManager.default.isReadableFile(atPath: url.path) { return url }
        loading = true
        error = nil
        defer { loading = false }
        let fetched = try await ContentFiles.file(digest: file.digest, name: file.name, server: model?.server)
        url = fetched
        return fetched
    }

    private func dragProvider() -> NSItemProvider {
        DocumentAttachmentDrag.provider(
            filename: url?.lastPathComponent ?? applicationLookupURL.lastPathComponent,
            type: UTType(filenameExtension: applicationLookupURL.pathExtension) ?? .data,
            resolve: { try await preparedURL() }, onError: { error = $0.localizedDescription })
    }

    private func save(_ source: URL) async {
        let panel = NSSavePanel()
        panel.title = "Save Attachment"
        panel.nameFieldStringValue = source.lastPathComponent
        panel.canCreateDirectories = true
        if let type = UTType(filenameExtension: source.pathExtension) { panel.allowedContentTypes = [type] }
        let result = await withCheckedContinuation { continuation in
            panel.begin { continuation.resume(returning: $0) }
        }
        guard result == .OK, let destination = panel.url else { return }
        let accessing = destination.startAccessingSecurityScopedResource()
        defer { if accessing { destination.stopAccessingSecurityScopedResource() } }
        do {
            if source.resolvingSymlinksInPath() != destination.resolvingSymlinksInPath() {
                try Data(contentsOf: source).write(to: destination, options: .atomic)
            }
            error = nil
        } catch { self.error = error.localizedDescription }
    }
}
