import AppKit
import SwiftUI

/// Takes files and pictures dropped anywhere on a composer, through the same
/// pasteboard reading as the composer's text view, so a drop attaches the
/// same way wherever it lands. It sits behind the composer and never takes a
/// click: AppKit finds a drop's destination by the types a view registered,
/// not by hit testing, so it still receives drops over the composer's
/// controls, while the text view keeps the drops over itself.
struct ComposerDropTarget: NSViewRepresentable {
    let onAttachFiles: ([URL]) -> Bool

    func makeNSView(context: Context) -> DropView {
        let view = DropView()
        view.onAttachFiles = onAttachFiles
        view.registerForDraggedTypes(ComposerPasteboardAttachments.types)
        return view
    }

    func updateNSView(_ view: DropView, context: Context) {
        view.onAttachFiles = onAttachFiles
    }

    @MainActor
    final class DropView: NSView {
        var onAttachFiles: ([URL]) -> Bool = { _ in false }

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
            ComposerPasteboardAttachments.holdsAttachments(sender.draggingPasteboard) ? .copy : []
        }

        override func draggingUpdated(_ sender: any NSDraggingInfo) -> NSDragOperation {
            draggingEntered(sender)
        }

        override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
            ComposerPasteboardAttachments.attach(from: sender.draggingPasteboard, to: onAttachFiles)
        }
    }
}

/// Files and pictures on a pasteboard (pasted or dropped) become attachments,
/// never text: inserted as text they would only leave their path behind.
@MainActor
enum ComposerPasteboardAttachments {
    static let types: [NSPasteboard.PasteboardType] = [.fileURL, .png, .tiff]

    private static var temporaryAttachmentFolders: Set<URL> = []

    /// Whether `attach(from:to:)` would take what the pasteboard holds.
    static func holdsAttachments(_ pasteboard: NSPasteboard) -> Bool {
        if pasteboard.canReadObject(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) { return true }
        return holdsPicture(pasteboard)
    }

    /// Reports whether the pasteboard held a file or picture; the attaching
    /// side says why one it could not take was refused. Text copied with a
    /// picture of itself (as word processors copy) stays text; a picture whose
    /// only text is its address (as browsers copy an image) is attached.
    @discardableResult
    static func attach(from pasteboard: NSPasteboard, to onAttachFiles: ([URL]) -> Bool) -> Bool {
        let urls = (pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL]) ?? []
        if !urls.isEmpty {
            _ = onAttachFiles(urls)
            return true
        }
        guard holdsPicture(pasteboard) else { return false }
        let picture: (data: Data, name: String)
        if let png = pasteboard.data(forType: .png) {
            picture = (png, "Pasted Image.png")
        } else if let tiff = pasteboard.data(forType: .tiff) {
            picture = (tiff, "Pasted Image.tiff")
        } else {
            return false
        }
        let folder = FileManager.default.temporaryDirectory.appending(path: "wovenmatter-paste-" + UUID().uuidString, directoryHint: .isDirectory)
        let file = folder.appending(path: picture.name)
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try picture.data.write(to: file, options: .atomic)
            temporaryAttachmentFolders.insert(folder)
            if onAttachFiles([file]) { return true }
        } catch {
            try? FileManager.default.removeItem(at: folder)
            return true
        }
        releaseTemporaryAttachments([file])
        return true
    }

    static func releaseTemporaryAttachments(_ urls: [URL]) {
        for url in urls {
            let folder = url.deletingLastPathComponent()
            guard temporaryAttachmentFolders.remove(folder) != nil else { continue }
            try? FileManager.default.removeItem(at: folder)
        }
    }

    private static func holdsPicture(_ pasteboard: NSPasteboard) -> Bool {
        guard pasteboard.availableType(from: [.png, .tiff]) != nil else { return false }
        return pasteboard.string(forType: .string).map(isLink) ?? true
    }

    /// One address and nothing else.
    private static func isLink(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return !trimmed.isEmpty && !trimmed.contains(where: \.isWhitespace) && URL(string: trimmed)?.scheme != nil
    }
}
