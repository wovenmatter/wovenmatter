import AppKit
import SwiftUI
import WovenProtocol

/// The images on a message, shown as pictures in sessions and channel chats
/// alike: those the person sent, in their bubble, and those an agent
/// handed back (`send_file`), under its reply. Each loads by digest through
/// this Mac's server, which fetches it from the machine that holds it, and
/// opens over the window when clicked, with the message's other pictures a
/// click of an arrow away.
struct ConversationAttachmentImages: View {
    let images: [Attachment]
    /// The person's sit at the bubble's trailing edge; an agent's at the reply's leading edge.
    var alignment: HorizontalAlignment = .trailing

    var body: some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 120, maximum: 220), spacing: ConversationMetrics.labelGap)],
                  alignment: alignment, spacing: ConversationMetrics.labelGap) {
            ForEach(images, id: \.digest) { image in
                ConversationAttachmentImage(attachment: image, gallery: images)
            }
        }
        .frame(maxWidth: .infinity, alignment: alignment == .leading ? .leading : .trailing)
    }
}

private struct ConversationAttachmentImage: View {
    let attachment: Attachment
    /// The message's pictures, this one among them, for the viewer's arrows.
    let gallery: [Attachment]
    @Environment(\.workspaceApplicationModel) private var model
    private var capturePreview = DocumentPreviewAction()
    @Environment(\.openImageViewer) private var openImageViewer
    @State private var file: URL?
    @State private var image: NSImage?
    @State private var failed = false

    var body: some View {
        Button(action: open) {
            Group {
                if let image {
                    Image(nsImage: image)
                        .resizable()
                        .scaledToFit()
                } else {
                    Image(systemName: failed ? "photo.badge.exclamationmark" : "photo")
                        .font(.system(size: 18))
                        .foregroundStyle(WovenPalette.mutedForeground)
                        .frame(width: 120, height: 90)
                        .background(WovenPalette.foreground.opacity(0.055))
                }
            }
            .frame(maxHeight: 180)
            .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(file == nil)
        .accessibilityLabel(attachment.name)
        .help(failed ? "\(attachment.name) is not available on this Mac." : attachment.name)
        .contextMenu {
            Button("Preview") { open() }
            Button("Save As…") { save() }
            Button("Open in Default App") { if let file { NSWorkspace.shared.open(file) } }
            Button("Reveal in Finder") { if let file { NSWorkspace.shared.activateFileViewerSelecting([file]) } }
        }
        .task(id: attachment.digest) { await load() }
    }

    private func load() async {
        guard image == nil else { return }
        do {
            let url = try await ContentFiles.file(digest: attachment.digest, name: attachment.name, server: model?.server)
            let data = try await Task.detached { try Data(contentsOf: url) }.value
            guard let picture = NSImage(data: data) else { failed = true; return }
            file = url
            image = picture
        } catch is CancellationError {
        } catch {
            failed = true
        }
    }

    /// Saves a copy where the person chooses.
    private func save() {
        guard let file else { return }
        let panel = NSSavePanel()
        panel.title = "Save Image"
        panel.nameFieldStringValue = attachment.name
        panel.canCreateDirectories = true
        panel.begin { result in
            guard result == .OK, let destination = panel.url, destination != file else { return }
            try? FileManager.default.removeItem(at: destination)
            try? FileManager.default.copyItem(at: file, to: destination)
        }
    }

    private func open() {
        guard let file else { return }
        let items = gallery.map(ImageViewerItem.init(attachment:))
        if let openImageViewer, let request = ImageViewerRequest(items: items, selected: ImageViewerItem(attachment: attachment).id) {
            openImageViewer(request)
        } else if let openPreview = capturePreview() {
            openPreview(file, nil)
        } else {
            NSWorkspace.shared.open(file)
        }
    }
}
