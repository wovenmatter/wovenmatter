import SwiftUI
import UIKit
import UniformTypeIdentifiers
import WovenProtocol

/// One Library item: its preview (an image's thumbnail, or the link or file
/// symbol the Mac uses), its title, the link's site or the file's type and
/// size, and the chat it came from and when. Tapping opens it; its menu
/// opens it, opens the chat, and copies a link.
struct LibraryItemRow: View {
    let model: MobileModel
    let item: WorkspaceLibraryItem
    let preparing: Bool
    let open: () -> Void
    let openChat: () -> Void
    @ScaledMetric(relativeTo: .body) private var previewSize: CGFloat = 48

    var body: some View {
        Button(action: open) {
            HStack(spacing: 12) {
                LibraryItemPreview(model: model, item: item, size: previewSize)
                VStack(alignment: .leading, spacing: 2) {
                    Text(item.title)
                        .font(.body)
                        .foregroundStyle(item.kind == .link ? WovenPalette.success : WovenPalette.foreground)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                    if !detail.isEmpty {
                        Text(detail).font(.caption).foregroundStyle(WovenPalette.mutedForeground).lineLimit(1)
                    }
                    Text("\(item.conversationTitle) · \(folderRowTime(item.sentAt))")
                        .font(.caption).foregroundStyle(WovenPalette.mutedForeground).lineLimit(1)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                if preparing { ProgressView().controlSize(.small) }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(FolderRowButtonStyle())
        .disabled(preparing)
        .contextMenu {
            Button(item.kind == .link ? "Open in browser" : "Preview", action: open)
            Button("Open chat", action: openChat)
            if let url = item.webURL {
                Button("Copy link") { UIPasteboard.general.url = url }
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityHint(item.kind == .link ? "Opens in the browser" : "Opens a preview")
        .accessibilityIdentifier("library-item-\(item.id)")
    }

    /// A link's site, or a file's type and size.
    private var detail: String {
        guard let attachment = item.attachment else { return item.detail }
        let type = UTType(mimeType: attachment.mimeType)?.localizedDescription
            ?? UTType(filenameExtension: (attachment.name as NSString).pathExtension)?.localizedDescription
        return [type, item.detail].compactMap { $0 }.joined(separator: " · ")
    }
}

/// An image's thumbnail, fetched through the device's core (which fetches it
/// from a machine when it lacks it), or the link or file symbol.
private struct LibraryItemPreview: View {
    let model: MobileModel
    let item: WorkspaceLibraryItem
    let size: CGFloat
    @Environment(\.wovenTheme) private var theme
    @Environment(\.displayScale) private var displayScale
    @State private var thumbnail: UIImage?

    var body: some View {
        ZStack {
            theme.palette.themeWhisper
            if let thumbnail {
                Image(uiImage: thumbnail).resizable().scaledToFill()
            } else {
                Image(systemName: symbol)
                    .font(.system(size: size * 0.4))
                    .foregroundStyle(WovenPalette.primary)
            }
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: WovenMetrics.controlRadius, style: .continuous))
        .accessibilityHidden(true)
        .task(id: item.attachment?.digest) { await loadThumbnail() }
    }

    private var symbol: String {
        switch item.kind {
        case .link: "link"
        case .image: "photo"
        case .file: "doc"
        }
    }

    private func loadThumbnail() async {
        guard item.kind == .image, let attachment = item.attachment, thumbnail == nil else { return }
        guard let file = try? await ContentFiles.file(digest: attachment.digest, name: attachment.name, server: model.app.server),
              let image = UIImage(contentsOfFile: file.path) else { return }
        // Filling the square, at the screen's scale, in the image's own proportions.
        let side = size * displayScale
        let fill = max(side / max(image.size.width, 1), side / max(image.size.height, 1))
        let target = CGSize(width: image.size.width * min(fill, 1), height: image.size.height * min(fill, 1))
        thumbnail = await image.byPreparingThumbnail(ofSize: target) ?? image
    }
}
