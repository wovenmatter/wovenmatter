import AppKit
import SwiftUI
import WovenProtocol

/// The images the person sent with a message, shown as pictures in its bubble
/// in sessions, bot chats and the Forum alike. Each loads by digest through
/// this Mac's server, which fetches it from the machine that holds it, and
/// opens in the preview when clicked.
struct ConversationAttachmentImages: View {
    let images: [Attachment]

    var body: some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 120, maximum: 220), spacing: ConversationMetrics.labelGap)],
                  alignment: .trailing, spacing: ConversationMetrics.labelGap) {
            ForEach(images, id: \.digest) { image in
                ConversationAttachmentImage(attachment: image)
            }
        }
        .frame(maxWidth: .infinity, alignment: .trailing)
    }
}

private struct ConversationAttachmentImage: View {
    let attachment: Attachment
    @Environment(\.workspaceApplicationModel) private var model
    @Environment(\.openDocumentPreview) private var openPreview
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

    private func open() {
        guard let file else { return }
        if let openPreview { openPreview(file, nil) } else { NSWorkspace.shared.open(file) }
    }
}
