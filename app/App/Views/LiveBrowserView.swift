import AppKit
import SwiftUI
import WovenProtocol

/// Unlike a synced address, a live tab stays in its original browser.
struct LiveBrowserView: View {
    @Bindable var model: ApplicationModel
    @Environment(\.dismiss) private var dismiss
    @State private var machine = ""
    @State private var tab = ""
    @State private var tabs: [LiveBrowserTab] = []
    @State private var status: String?
    @State private var connection: LiveBrowserConnection?

    private var hosts: [Machine] {
        model.machines.machines.filter { model.settings.values[BackgroundAccess.key(machine: $0.id)]?.bool == true }
    }

    var body: some View {
        VStack(spacing: 12) {
            HStack {
                Text("Live browsers").font(.headline)
                Spacer()
                Picker("Machine", selection: $machine) {
                    ForEach(hosts) { host in
                        Text(host.isOnline ? host.name : host.name + " (offline)").tag(host.id)
                    }
                }.fixedSize()
                Button("Done") { dismiss() }
            }
            if let connection, !tab.isEmpty {
                Picker("Page", selection: $tab) {
                    ForEach(tabs) { entry in
                        Text(entry.title.isEmpty ? entry.url : entry.title).lineLimit(1).tag(entry.id)
                    }
                }
                LivePage(connection: connection, tab: tab).id(tab)
            } else {
                ContentUnavailableView(status ?? "No live tabs", systemImage: "rectangle.on.rectangle",
                    description: Text("Pages that agents open in a background browser appear here."))
            }
        }
        .padding(18)
        .frame(minWidth: 680, idealWidth: 960, minHeight: 480, idealHeight: 680)
        .onChange(of: hosts.map(\.id), initial: true) { _, ids in
            if !ids.contains(machine) { machine = hosts.first(where: \.isOnline)?.id ?? ids.first ?? "" }
        }
        .task(id: machine) {
            connection = nil
            tabs = []
            tab = ""
            status = nil
            guard let server = model.server, let local = model.thisMachineID, !machine.isEmpty,
                  let key = ServerEntry.browserWindowKey(machine: local) else {
                status = "No browser host available"
                return
            }
            let link = LiveBrowserConnection(server: server, machine: machine, key: key.base64EncodedString())
            connection = link
            while !Task.isCancelled {
                do {
                    let reply = try await link.send(.list, tab: nil)
                    try Task.checkCancellation()
                    tabs = reply.tabs ?? []
                    if !tabs.contains(where: { $0.id == tab }) { tab = tabs.first?.id ?? "" }
                    status = nil
                } catch {
                    if Task.isCancelled { return }
                    tabs = []
                    tab = ""
                    status = error.localizedDescription
                }
                try? await Task.sleep(for: .seconds(2))
            }
        }
    }
}

@MainActor
private struct LiveBrowserConnection {
    let server: ServerConnection
    let machine: String
    let key: String
    let viewer = UUID()

    func send(_ action: LiveBrowserCommand.Action, tab: String?, sequence: Int? = nil,
              point: CGPoint? = nil, text: String? = nil) async throws -> LiveBrowserReply {
        var cmd = LiveBrowserCommand(action, tab: tab, viewer: viewer)
        cmd.sequence = sequence
        cmd.x = point.map { Double($0.x) }
        cmd.y = point.map { Double($0.y) }
        cmd.text = text
        return try await server.call(ViewLiveBrowser(key: key, machine: machine, command: cmd))
    }
}

private struct LivePage: View {
    let connection: LiveBrowserConnection
    let tab: String
    @State private var frame: NSImage?
    @State private var address = ""
    @State private var control = false
    @State private var busy = false
    @State private var failure: String?
    @State private var queue: [LiveInput] = []
    @State private var sending = false
    @State private var visible = false

    var body: some View {
        VStack(spacing: 10) {
            HStack {
                Button("Back", systemImage: "chevron.left") { send(.init(.back)) }
                    .labelStyle(.iconOnly).disabled(!control)
                Button("Forward", systemImage: "chevron.right") { send(.init(.forward)) }
                    .labelStyle(.iconOnly).disabled(!control)
                Button("Reload", systemImage: "arrow.clockwise") { send(.init(.reload)) }
                    .labelStyle(.iconOnly).disabled(!control)
                Text(address).font(.callout).lineLimit(1).truncationMode(.middle)
                    .foregroundStyle(.secondary).help(address)
                Spacer()
                Button(control ? "Release control" : busy ? "In use" : "Take control") {
                    send(.init(control ? .release : .take))
                }.disabled((busy && !control) || sending || frame == nil)
                Button("Close tab", systemImage: "xmark") { send(.init(.close)) }
                    .labelStyle(.iconOnly).disabled(!control)
            }
            if let failure { Text(failure).font(.callout).foregroundStyle(.secondary) }
            ZStack {
                if let frame {
                    Image(nsImage: frame).resizable()
                    if control { LiveInputSurface(send: send) }
                } else { ProgressView("Connecting…") }
            }
            .aspectRatio(1.6, contentMode: .fit)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color.black)
            .clipShape(RoundedRectangle(cornerRadius: 7))
            Text(control ? "You have control. Release control to let the agent continue." : "Watching live. Take control to interact with this page.")
                .font(.callout).foregroundStyle(.secondary)
        }
        .task {
            visible = true
            var sequence: Int?
            // One frame outstanding. A slow link skips intermediate frames.
            while !Task.isCancelled {
                do {
                    let reply = try await connection.send(.frame, tab: tab, sequence: sequence)
                    try Task.checkCancellation()
                    if let jpeg = reply.frame, let bytes = Data(base64Encoded: jpeg), let image = NSImage(data: bytes) {
                        frame = image
                        sequence = reply.sequence
                    }
                    address = reply.url ?? ""
                    if !sending { control = reply.controlling == true; busy = reply.busy == true }
                    try await Task.sleep(for: .milliseconds(65))
                } catch {
                    if Task.isCancelled { return }
                    control = false
                    frame = nil
                    sequence = nil
                    failure = "Connection interrupted. Reconnecting…"
                    try? await Task.sleep(for: .seconds(1))
                    failure = nil
                }
            }
        }
        .onDisappear {
            visible = false
            queue = []
            Task { _ = try? await connection.send(.release, tab: tab) }
        }
    }

    private func send(_ input: LiveInput) {
        if input.action == .move, queue.last?.action == .move { queue.removeLast() }
        if queue.count >= 100 {
            queue = [.init(.release)]
            failure = "Input paused. Take control again when the connection improves."
        } else { queue.append(input) }
        guard !sending else { return }
        sending = true
        Task {
            defer { sending = false }
            while visible, !queue.isEmpty {
                let next = queue.removeFirst()
                do {
                    let reply = try await connection.send(next.action, tab: tab, point: next.point, text: next.text)
                    control = reply.controlling == true
                    busy = reply.busy == true
                    failure = nil
                } catch {
                    failure = error.localizedDescription
                    queue = []
                    break
                }
            }
        }
    }
}

private struct LiveInput {
    let action: LiveBrowserCommand.Action
    var point: CGPoint?
    var text: String?
    init(_ action: LiveBrowserCommand.Action, point: CGPoint? = nil, text: String? = nil) {
        self.action = action
        self.point = point
        self.text = text
    }
}

/// AppKit owns only first responder and raw events inside the fitted image.
private struct LiveInputSurface: NSViewRepresentable {
    let send: (LiveInput) -> Void
    func makeNSView(context: Context) -> Surface { Surface() }
    func updateNSView(_ view: Surface, context: Context) { view.send = send }

    final class Surface: NSView {
        var send: ((LiveInput) -> Void)?
        override var acceptsFirstResponder: Bool { true }
        override var isFlipped: Bool { true }
        override func viewDidMoveToWindow() { window?.makeFirstResponder(self) }
        override func updateTrackingAreas() {
            super.updateTrackingAreas()
            trackingAreas.forEach(removeTrackingArea)
            addTrackingArea(NSTrackingArea(rect: .zero, options: [.inVisibleRect, .activeInKeyWindow, .mouseMoved], owner: self))
        }
        private func point(_ event: NSEvent) -> CGPoint {
            let p = convert(event.locationInWindow, from: nil)
            return CGPoint(x: min(1279, max(0, p.x * 1280 / max(1, bounds.width))),
                           y: min(799, max(0, p.y * 800 / max(1, bounds.height))))
        }
        override func mouseDown(with event: NSEvent) {
            window?.makeFirstResponder(self)
            send?(.init(.down, point: point(event)))
        }
        override func mouseUp(with event: NSEvent) { send?(.init(.up, point: point(event))) }
        override func mouseDragged(with event: NSEvent) { send?(.init(.move, point: point(event))) }
        override func mouseMoved(with event: NSEvent) { send?(.init(.move, point: point(event))) }
        override func scrollWheel(with event: NSEvent) {
            let scale: CGFloat = event.hasPreciseScrollingDeltas ? -1 : -30
            send?(.init(.wheel, point: CGPoint(x: event.scrollingDeltaX * scale, y: event.scrollingDeltaY * scale)))
        }
        override func keyDown(with event: NSEvent) {
            let keys: [UInt16: String] = [36:"Enter", 48:"Tab", 51:"Backspace", 53:"Escape", 117:"Delete",
                                          123:"ArrowLeft", 124:"ArrowRight", 125:"ArrowDown", 126:"ArrowUp"]
            if let key = keys[event.keyCode] {
                send?(.init(.key, text: (event.modifierFlags.contains(.shift) ? "Shift+" : "") + key))
            } else if let text = event.characters, !text.isEmpty, event.modifierFlags.isDisjoint(with: [.control, .command]) {
                send?(.init(.text, text: text))
            } else { super.keyDown(with: event) }
        }
    }
}
