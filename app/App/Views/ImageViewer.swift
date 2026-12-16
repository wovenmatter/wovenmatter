import AppKit
import SwiftUI
import WovenProtocol

/// One picture the viewer can show: a file on this Mac, or one in the
/// content store, fetched by its digest the first time it shows.
struct ImageViewerItem: Identifiable, Equatable {
    enum Source: Equatable {
        case file(URL)
        case content(Attachment)
    }

    let name: String
    let source: Source

    var id: String {
        switch source {
        case .file(let url): "file:" + url.path
        case .content(let attachment): "content:" + attachment.digest
        }
    }

    init(file: URL, name: String? = nil) {
        self.name = name ?? file.lastPathComponent
        source = .file(file)
    }

    init(attachment: Attachment) {
        name = attachment.name
        source = .content(attachment)
    }
}

/// The pictures of one message (or one composer) and the one clicked. The
/// arrows go through them in order and wrap at either end.
struct ImageViewerRequest: Identifiable, Equatable {
    let id = UUID()
    let items: [ImageViewerItem]
    let index: Int

    init?(items: [ImageViewerItem], selected: String) {
        guard let index = items.firstIndex(where: { $0.id == selected }) else { return nil }
        self.items = items
        self.index = index
    }
}

private struct OpenImageViewerKey: EnvironmentKey {
    static let defaultValue: (@MainActor (ImageViewerRequest) -> Void)? = nil
}

extension EnvironmentValues {
    /// Shows pictures over the window, in place of the chat, with the
    /// window's own viewer. Nil where no window shows one.
    var openImageViewer: (@MainActor (ImageViewerRequest) -> Void)? {
        get { self[OpenImageViewerKey.self] }
        set { self[OpenImageViewerKey.self] = newValue }
    }
}

/// Pictures over the whole window, dimmed behind: the picture fitted to the
/// window, its name and place under it, Close at the top corner and, for
/// more than one, an arrow on each side. Clicking the picture zooms it to
/// twice its fitted size at the click, and clicking again fits it; pinching,
/// Command or Control and scrolling, or plus and minus zoom up to eight
/// times; dragging or scrolling pans a zoomed picture. The left and right
/// arrow keys go to the previous and next picture, Escape or a click on
/// the dimmed area closes it.
struct ImageViewerOverlay: View {
    let request: ImageViewerRequest
    let onClose: () -> Void

    @Environment(\.workspaceApplicationModel) private var model
    @State private var offset = 0
    @State private var loaded: [String: NSImage] = [:]
    @State private var failed: Set<String> = []
    @State private var zoom = ImageZoomController()
    @State private var keys = ImageViewerKeys()

    private var count: Int { request.items.count }
    private var index: Int { ((request.index + offset) % count + count) % count }
    private var item: ImageViewerItem { request.items[index] }

    var body: some View {
        GeometryReader { geometry in
            let media = Self.mediaSize(in: geometry.size)
            ZStack {
                Color.black.opacity(0.8)
                    .contentShape(Rectangle())
                    .onTapGesture(perform: onClose)
                    .accessibilityHidden(true)
                VStack(spacing: 8) {
                    picture(fitting: media)
                    caption
                        .frame(maxWidth: media.width)
                }
                if count > 1 {
                    HStack {
                        navigationButton(-1)
                        Spacer(minLength: 0)
                        navigationButton(1)
                    }
                    .padding(.horizontal, 16)
                }
                VStack {
                    HStack {
                        Spacer(minLength: 0)
                        closeButton
                    }
                    Spacer(minLength: 0)
                }
                .padding(.top, 40)
                .padding(.trailing, 16)
            }
            .frame(width: geometry.size.width, height: geometry.size.height)
        }
        .ignoresSafeArea()
        .accessibilityElement(children: .contain)
        .accessibilityLabel(count > 1 ? "Expanded image preview, \(index + 1) of \(count)" : "Expanded image preview")
        .accessibilityAddTraits(.isModal)
        // The window the viewer shows in, whether or not it is the key window yet.
        .background(ImageViewerWindowReader { window in keys.start(in: window) { handle($0) } })
        .onDisappear { keys.stop() }
        .task(id: item.id) { await load(item) }
    }

    @ViewBuilder
    private func picture(fitting media: CGSize) -> some View {
        if let image = loaded[item.id] {
            let fitted = Self.fittedSize(image.size, in: media)
            ZoomableImage(image: image, name: item.name, controller: zoom)
                .id(item.id)
                .frame(width: fitted.width, height: fitted.height)
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(.white.opacity(0.14), lineWidth: 1)
                }
                .shadow(color: .black.opacity(0.4), radius: 24, y: 8)
        } else if failed.contains(item.id) {
            VStack(spacing: 12) {
                Image(systemName: "photo.badge.exclamationmark")
                    .font(.system(size: 22))
                Text("Image unavailable. The file may have been moved or deleted, or its machine is offline.")
                    .font(.system(size: 13))
                    .multilineTextAlignment(.center)
            }
            .foregroundStyle(.white)
            .padding(24)
            .frame(width: min(media.width, 512), height: 192)
            .background(.black, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(.white.opacity(0.14), lineWidth: 1)
            }
        } else {
            ProgressView()
                .controlSize(.regular)
                .tint(.white)
                .frame(width: min(media.width, 512), height: 192)
        }
    }

    private var caption: some View {
        Text(count > 1 ? "\(item.name) (\(index + 1)/\(count))" : item.name)
            .font(.system(size: 12))
            .foregroundStyle(.white.opacity(0.8))
            .lineLimit(1)
            .truncationMode(.middle)
            .accessibilityAddTraits(.updatesFrequently)
    }

    private var closeButton: some View {
        Button(action: onClose) {
            Image(systemName: "xmark")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 32, height: 32)
                .background(.black.opacity(0.65), in: Circle())
                .overlay { Circle().strokeBorder(.white.opacity(0.2), lineWidth: 1) }
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .help("Close (Esc)")
        .accessibilityLabel("Close image preview")
    }

    private func navigationButton(_ direction: Int) -> some View {
        ImageViewerNavigationButton(direction: direction) { navigate(direction) }
    }

    private func navigate(_ direction: Int) {
        guard count > 1 else { return }
        offset += direction
    }

    /// The viewer's keys, before anything else in the window sees them.
    /// Every key without Command is the viewer's while it shows.
    private func handle(_ event: NSEvent) -> Bool {
        let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if modifiers.contains(.command) { return false }
        switch event.keyCode {
        case 53: onClose()                                       // Escape
        case 123: if !zoom.pan(.left) { navigate(-1) }            // Left arrow
        case 124: if !zoom.pan(.right) { navigate(1) }            // Right arrow
        case 126: zoom.pan(.up)                                   // Up arrow
        case 125: zoom.pan(.down)                                 // Down arrow
        case 36, 76, 49: if !event.isARepeat { zoom.toggle() }   // Return, Enter, Space
        default:
            switch event.charactersIgnoringModifiers {
            case "+", "=": zoom.zoom(by: 1.5)
            case "-", "_": zoom.zoom(by: 1 / 1.5)
            case "0": zoom.fit()
            default: break
            }
        }
        return true
    }

    private func load(_ item: ImageViewerItem) async {
        guard loaded[item.id] == nil, !failed.contains(item.id) else { return }
        do {
            let url: URL = switch item.source {
            case .file(let url): url
            case .content(let attachment):
                try await ContentFiles.file(digest: attachment.digest, name: attachment.name, server: model?.server)
            }
            let data = try await Task.detached { try Data(contentsOf: url) }.value
            guard let image = NSImage(data: data) else { failed.insert(item.id); return }
            loaded[item.id] = image
        } catch is CancellationError {
        } catch {
            failed.insert(item.id)
        }
    }

    /// The most a picture may take: nearly all of the window, leaving room
    /// for Close above it, its caption under it and an arrow on each side.
    static func mediaSize(in window: CGSize) -> CGSize {
        let width = window.width * 0.92 - (window.width >= 640 ? 96 : 0)
        let height = min(window.height * 0.86, window.height - 160)
        return CGSize(width: max(1, width), height: max(1, height))
    }

    /// A picture at its own size, or smaller to fit, never larger.
    static func fittedSize(_ natural: CGSize, in media: CGSize) -> CGSize {
        guard natural.width > 0, natural.height > 0 else { return media }
        let scale = min(1, media.width / natural.width, media.height / natural.height)
        return CGSize(width: max(1, (natural.width * scale).rounded()), height: max(1, (natural.height * scale).rounded()))
    }
}

private struct ImageViewerNavigationButton: View {
    let direction: Int
    let action: () -> Void
    @State private var hovered = false

    var body: some View {
        Button(action: action) {
            Image(systemName: direction < 0 ? "chevron.left" : "chevron.right")
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(.white.opacity(hovered ? 1 : 0.9))
                .frame(width: 36, height: 36)
                .background(.white.opacity(hovered ? 0.1 : 0), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
        .help(direction < 0 ? "Previous image (←)" : "Next image (→)")
        .accessibilityLabel(direction < 0 ? "Previous image" : "Next image")
    }
}

/// Holds the viewer's keys while it shows: the window's first responder
/// (such as the composer) gives up focus, and gets it back on close.
@MainActor final class ImageViewerKeys {
    private var monitor: Any?
    private weak var window: NSWindow?
    private weak var previousResponder: NSResponder?

    func start(in window: NSWindow, _ handle: @escaping @MainActor (NSEvent) -> Bool) {
        guard monitor == nil else { return }
        self.window = window
        previousResponder = window.firstResponder
        window.makeFirstResponder(nil)
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak window] event in
            guard let window, event.window === window else { return event }
            return MainActor.assumeIsolated { handle(event) } ? nil : event
        }
    }

    func stop() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        if let window, let previousResponder, window.firstResponder == nil || window.firstResponder === window {
            window.makeFirstResponder(previousResponder)
        }
    }
}

/// Tells the viewer which window it is in, once it is in one.
private struct ImageViewerWindowReader: NSViewRepresentable {
    let onWindow: @MainActor (NSWindow) -> Void

    func makeNSView(context: Context) -> NSView {
        let view = WindowView()
        view.onWindow = onWindow
        return view
    }

    func updateNSView(_ view: NSView, context: Context) {}

    private final class WindowView: NSView {
        var onWindow: (@MainActor (NSWindow) -> Void)?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let window { onWindow?(window) }
        }

        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }
}

/// Reaches the picture's scroll view for the viewer's keys.
@MainActor final class ImageZoomController {
    enum Direction { case left, right, up, down }
    fileprivate weak var view: ImageZoomScrollView?

    func toggle() { view?.toggleZoom(at: nil) }
    func zoom(by factor: CGFloat) { view?.zoom(to: (view?.magnification ?? 1) * factor, at: nil) }
    func fit() { view?.zoom(to: 1, at: nil) }

    /// Moves a zoomed picture; false when it cannot move that way, so the
    /// arrows go to the next picture.
    @discardableResult
    func pan(_ direction: Direction) -> Bool { view?.pan(direction) ?? false }
}

/// A picture that zooms in place: AppKit's own magnification, so pinching,
/// smart zoom and scrolling work as they do across macOS.
private struct ZoomableImage: NSViewRepresentable {
    let image: NSImage
    let name: String
    let controller: ImageZoomController

    func makeNSView(context: Context) -> ImageZoomScrollView {
        let view = ImageZoomScrollView(image: image)
        view.setAccessibilityLabel("\(name), zoomable image")
        controller.view = view
        return view
    }

    func updateNSView(_ view: ImageZoomScrollView, context: Context) {
        controller.view = view
        view.show(image)
    }
}

private final class ImageZoomScrollView: NSScrollView {
    static let maximumZoom: CGFloat = 8
    private let imageView = ImageZoomDocumentView()
    private var fittedSize: CGSize = .zero

    init(image: NSImage) {
        super.init(frame: .zero)
        drawsBackground = false
        backgroundColor = .clear
        hasHorizontalScroller = true
        hasVerticalScroller = true
        autohidesScrollers = true
        scrollerStyle = .overlay
        allowsMagnification = true
        minMagnification = 1
        maxMagnification = Self.maximumZoom
        contentView.drawsBackground = false
        imageView.imageScaling = .scaleAxesIndependently
        imageView.image = image
        imageView.scrollView = self
        documentView = imageView
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func show(_ image: NSImage) {
        guard imageView.image !== image else { return }
        imageView.image = image
        magnification = 1
    }

    override func layout() {
        super.layout()
        // The picture fills the view at its fitted size; a new size fits it again.
        let size = bounds.size
        guard size != fittedSize else { return }
        fittedSize = size
        magnification = 1
        imageView.frame = CGRect(origin: .zero, size: size)
    }

    // Command or Control and the wheel zoom at the pointer; the wheel alone pans.
    override func scrollWheel(with event: NSEvent) {
        let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        guard !modifiers.isDisjoint(with: [.command, .control]), event.scrollingDeltaY != 0 else {
            super.scrollWheel(with: event)
            return
        }
        let delta = event.scrollingDeltaY * (event.hasPreciseScrollingDeltas ? 1 : 16)
        zoom(to: magnification * exp(delta * 0.01), at: event.locationInWindow)
    }

    /// Twice the fitted size at the point (the center without one), or the fitted size again.
    func toggleZoom(at point: NSPoint?) {
        zoom(to: magnification > 1.01 ? 1 : 2, at: point)
    }

    /// Zooms keeping the picture's point under `windowPoint` (the center without one) where it is.
    func zoom(to value: CGFloat, at windowPoint: NSPoint?) {
        let clamped = min(Self.maximumZoom, max(1, value))
        guard abs(clamped - magnification) > 0.001 else { return }
        let center: NSPoint = if let windowPoint {
            imageView.convert(windowPoint, from: nil)
        } else {
            NSPoint(x: contentView.bounds.midX, y: contentView.bounds.midY)
        }
        setMagnification(clamped, centeredAt: center)
        imageView.window?.invalidateCursorRects(for: imageView)
    }

    func pan(_ direction: ImageZoomController.Direction) -> Bool {
        guard magnification > 1.001 else { return false }
        let clip = contentView.bounds
        let document = imageView.frame
        let step: CGFloat = 40 / magnification
        var origin = clip.origin
        switch direction {
        case .left:
            guard origin.x > 0.5 else { return false }
            origin.x -= step
        case .right:
            guard origin.x < document.width - clip.width - 0.5 else { return false }
            origin.x += step
        case .up:
            origin.y += imageView.isFlipped ? -step : step
        case .down:
            origin.y += imageView.isFlipped ? step : -step
        }
        origin.x = min(max(0, origin.x), max(0, document.width - clip.width))
        origin.y = min(max(0, origin.y), max(0, document.height - clip.height))
        contentView.scroll(to: origin)
        reflectScrolledClipView(contentView)
        return true
    }
}

/// The picture inside the scroll view: a click zooms, a drag pans.
private final class ImageZoomDocumentView: NSImageView {
    weak var scrollView: ImageZoomScrollView?
    private var dragStart: (point: NSPoint, origin: NSPoint)?
    private var dragged = false

    override var acceptsFirstResponder: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func resetCursorRects() {
        let zoomed = (scrollView?.magnification ?? 1) > 1.001
        addCursorRect(visibleRect, cursor: zoomed ? .openHand : .zoomIn)
    }

    override func mouseDown(with event: NSEvent) {
        dragged = false
        guard let scrollView, scrollView.magnification > 1.001 else {
            dragStart = nil
            return
        }
        dragStart = (event.locationInWindow, scrollView.contentView.bounds.origin)
        NSCursor.closedHand.push()
    }

    override func mouseDragged(with event: NSEvent) {
        guard let scrollView, let dragStart else { return }
        let dx = event.locationInWindow.x - dragStart.point.x
        let dy = event.locationInWindow.y - dragStart.point.y
        if hypot(dx, dy) > 4 { dragged = true }
        let scale = scrollView.magnification
        let clip = scrollView.contentView.bounds
        var origin = NSPoint(x: dragStart.origin.x - dx / scale, y: dragStart.origin.y + (isFlipped ? dy : -dy) / scale)
        origin.x = min(max(0, origin.x), max(0, frame.width - clip.width))
        origin.y = min(max(0, origin.y), max(0, frame.height - clip.height))
        scrollView.contentView.scroll(to: origin)
        scrollView.reflectScrolledClipView(scrollView.contentView)
    }

    override func mouseUp(with event: NSEvent) {
        if dragStart != nil { NSCursor.pop() }
        dragStart = nil
        // A drag keeps the zoom; a click (not a double click) toggles it.
        guard !dragged, event.clickCount == 1 else { return }
        scrollView?.toggleZoom(at: event.locationInWindow)
    }
}
