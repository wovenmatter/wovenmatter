import SwiftUI
import WovenProtocol

/// Live, whole-system readings. Each row follows its own connection only
/// while the page is open, so a slow host never holds up the others.
struct UsageResourcePage: View {
    let model: ApplicationModel
    let refresh: Int
    @State private var windowVisible = false

    var body: some View {
        let devices = model.projectDevices
        VStack(alignment: .leading, spacing: 0) {
            ForEach(devices) { machine in
                if machine.id != devices.first?.id {
                    Divider().padding(.vertical, 22)
                }
                let server = model.machines.connection(for: machine.platform.isDevice ? nil : machine.id)
                ResourceSection(machine: machine, connection: server, refresh: windowVisible ? refresh : nil)
                    .id(server.map(ObjectIdentifier.init))
                    .id(machine.connection)
            }
            if devices.isEmpty {
                Text(model.machines.listError ?? "Waiting for machines…")
                    .foregroundStyle(WovenPalette.mutedForeground)
            }
        }
        .background(ResourceWindowVisibility(visible: $windowVisible))
    }
}

/// A monitoring window can be visible without having keyboard focus.
/// Pause requests only when AppKit reports the window is out of view.
private struct ResourceWindowVisibility: NSViewRepresentable {
    @Binding var visible: Bool

    func makeNSView(context: Context) -> Observer { Observer() }

    func updateNSView(_ view: Observer, context: Context) {
        view.visible = $visible
    }

    final class Observer: NSView {
        var visible: Binding<Bool>?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            let name = NSWindow.didChangeOcclusionStateNotification
            NotificationCenter.default.removeObserver(self, name: name, object: nil)
            if let window {
                NotificationCenter.default.addObserver(self, selector: #selector(update), name: name, object: window)
            }
            update()
        }

        @objc private func update() {
            Task { @MainActor [weak self] in
                guard let self else { return }
                visible?.wrappedValue = window?.occlusionState.contains(.visible) == true
            }
        }
    }
}

private struct ResourceSection: View {
    let machine: Machine
    let connection: ServerConnection?
    let refresh: Int?
    @State private var reading: MachineResources?
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 8) {
                Image(systemName: machine.platform.systemImage)
                    .accessibilityHidden(true)
                Text(machine.name)
                    .font(.system(size: 13, weight: .semibold))
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(machine.name)
                Text(machine.isThisMachine ? "This Mac" : machine.platform.displayName)
                    .foregroundStyle(WovenPalette.mutedForeground)
                Spacer(minLength: 0)
                if !machine.isOnline {
                    Text(machine.connection.displayName)
                        .foregroundStyle(WovenPalette.mutedForeground)
                } else if let reading {
                    thermal(reading)
                        .fixedSize(horizontal: true, vertical: false)
                } else {
                    Text(error ?? "Measuring…")
                        .foregroundStyle(WovenPalette.mutedForeground)
                }
            }
            .font(.system(size: 11.5))
            .accessibilityElement(children: .combine)
            if machine.isOnline, let reading {
                ResourceMeters(reading: reading, isDevice: machine.platform.isDevice)
            }
        }
        .task(id: refresh) {
            guard refresh != nil else {
                reading = nil
                error = nil
                return
            }
            guard machine.isOnline, let connection else { return }
            while !Task.isCancelled {
                let next = ContinuousClock.now + .seconds(5)
                do {
                    let result: MachineResources
                    if machine.platform.isDevice {
                        result = try await connection.call(OnDevice(machine.id, ReadResources()), timeout: .seconds(5))
                    } else {
                        guard connection.remote?.machine.id == machine.id else {
                            reading = nil
                            error = "Waiting for connection…"
                            return
                        }
                        result = try await connection.call(ReadResources(), timeout: .seconds(4))
                    }
                    guard !Task.isCancelled else { return }
                    reading = result
                    error = nil
                } catch {
                    guard !Task.isCancelled else { return }
                    reading = nil
                    if let failure = error as? ProtocolError, failure.code == .unknownMethod || failure.code == .refused {
                        self.error = failure.code == .unknownMethod || machine.platform.isDevice
                            ? "Update Woven Matter on this device to see its resources."
                            : "Resource request refused"
                        return
                    }
                    self.error = "Unavailable. Retrying…"
                }
                try? await Task.sleep(until: next, clock: .continuous)
            }
        }
    }

    @ViewBuilder private func thermal(_ reading: MachineResources) -> some View {
        let temperature = reading.temperatureCelsius.map { "\($0.formatted(.number.precision(.fractionLength(0)))) °C" }
        if let state = reading.thermalState {
            let description = switch state {
            case .nominal: "Normal"
            case .fair: "Warm"
            case .serious: "Serious"
            case .critical: "Critical"
            }
            let title = temperature.map { "CPU \($0)" } ?? "Thermal state"
            Label("\(title) · \(description)", systemImage: "thermometer.medium")
                .monospacedDigit()
                .foregroundStyle(state == .critical ? WovenPalette.danger :
                                    state == .serious ? WovenPalette.usageOrange : WovenPalette.mutedForeground)
                .help(temperature == nil ? "System thermal state reported by \(machine.name)"
                      : "Hottest CPU sensor and system thermal state reported by \(machine.name)")
        } else if let temperature {
            Label(temperature, systemImage: "thermometer.medium")
                .monospacedDigit()
                .foregroundStyle(WovenPalette.mutedForeground)
                .help("Hottest reported CPU or system chip sensor")
        } else {
            Text("Temperature unavailable").foregroundStyle(WovenPalette.mutedForeground)
        }
    }
}

private struct ResourceMeters: View {
    let reading: MachineResources
    let isDevice: Bool

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .top, spacing: 28) {
                meters(compact: false)
            }
            VStack(spacing: 12) {
                meters(compact: true)
            }
        }
    }

    @ViewBuilder private func meters(compact: Bool) -> some View {
        let cpu = reading.cpu.flatMap { (0...1).contains($0) ? $0 : nil }
        let processors = reading.logicalProcessors
        ResourceMeter(title: "CPU", fraction: cpu,
                      detail: processors == 1 ? "1 logical processor" : "\(processors) logical processors", compact: compact)
        capacity("Memory", used: reading.memory?.usedBytes, total: reading.memory?.totalBytes, style: .memory, compact: compact)
        let storage = reading.storage
        let used = storage.flatMap { disk -> Int64? in
            guard disk.availableBytes >= 0, disk.capacityBytes >= disk.availableBytes else { return nil }
            return disk.capacityBytes - disk.availableBytes
        }
        capacity("Storage", used: used, total: storage?.capacityBytes, style: .file, compact: compact)
            .help(isDevice ? "Storage isn’t shared by iPhones or iPads." : "Volume containing Woven Matter’s data folder")
    }

    private func capacity(_ title: String, used: Int64?, total: Int64?,
                          style: ByteCountFormatter.CountStyle, compact: Bool) -> some View {
        func bytes(_ value: Int64) -> String { ByteCountFormatter.string(fromByteCount: value, countStyle: style) }
        if let used, let total, total > 0, (0...total).contains(used) {
            return ResourceMeter(title: title, fraction: Double(used) / Double(total),
                                 detail: "\(bytes(used)) of \(bytes(total))", compact: compact)
        }
        return ResourceMeter(title: title, fraction: nil, detail: "", compact: compact)
    }
}

private struct ResourceMeter: View {
    let title: String
    let fraction: Double?
    let detail: String
    let compact: Bool

    private var percent: Int? { fraction.map { Int(($0 * 100).rounded()) } }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Text(title)
                Spacer(minLength: 0)
                if compact, fraction != nil { amount }
                if let percent {
                    let label = percent.formatted(.percent)
                    if percent >= 85 {
                        LucideIcon(glyph: .alertTriangle, size: 12)
                            .foregroundStyle(color)
                    }
                    Text(label)
                        .fontWeight(.semibold)
                        .accessibilityLabel(percent >= 85 ? "\(label), high usage" : label)
                } else {
                    Text("Unavailable").foregroundStyle(WovenPalette.mutedForeground)
                }
            }
            if let fraction {
                UsageLimitBar(remaining: fraction, pace: nil, color: color)
                if !compact { amount }
            }
        }
        .frame(minWidth: compact ? 0 : 158, maxWidth: .infinity)
        .font(.system(size: 11.5).monospacedDigit())
        .accessibilityElement(children: .combine)
    }

    private var amount: some View {
        Text(detail)
            .font(.system(size: 11).monospacedDigit())
            .foregroundStyle(WovenPalette.mutedForeground)
    }

    private var color: Color {
        guard let percent else { return WovenPalette.mutedForeground }
        if percent >= 95 { return WovenPalette.danger }
        if percent >= 85 { return WovenPalette.warning }
        return WovenPalette.success
    }
}
