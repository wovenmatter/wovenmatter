import AppKit
import CoreImage
import SwiftUI
import WovenProtocol

/// The iOS section on the Devices page.
struct SettingsAppleDevicesView: View {
    let devices: DevicesStore

    var body: some View {
        DisclosureGroup {
            AppleDeviceDetails(devices: devices)
        } label: {
            SettingsSection(
                title: "iOS",
                detail: "Woven Matter for iPhone and iPad is in beta and available only through TestFlight."
            ) {}
        }
    }
}

/// Scanning and pasting use the same link.
private struct AppleDeviceDetails: View {
    let devices: DevicesStore
    @State private var pendingRemoval: DeviceStatus?
    @State private var copiedLink: URL?

    var body: some View {
        SettingsSection {
            if let error = devices.errorMessage { SettingsError(error) }
            if let code = devices.connectionCode, devices.errorMessage == nil {
                connection(code)
            } else if devices.hasLoaded && devices.errorMessage == nil {
                SettingsEmpty("Connect this Mac to Tailscale to show its QR code and connection link.")
            }
            ForEach(devices.devices, id: \.device.id) { status in
                SettingsRow(title: status.device.name, detail: Self.detail(status)) {
                    Button("Remove…") { pendingRemoval = status }
                        .buttonStyle(SettingsQuietButtonStyle())
                        .accessibilityLabel("Remove \(status.device.name)")
                }
            }
        }
        .task(id: copiedLink) {
            guard copiedLink != nil else { return }
            do { try await Task.sleep(for: .seconds(2)); copiedLink = nil } catch {}
        }
        // A device's last sync is not a library change, so the section reads it again while it is open.
        .task {
            while !Task.isCancelled {
                await devices.reload()
                try? await Task.sleep(for: .seconds(30))
            }
        }
        .confirmationDialog(
            "Remove \(pendingRemoval?.device.name ?? "this device")?",
            isPresented: Binding(get: { pendingRemoval != nil }, set: { if !$0 { pendingRemoval = nil } }),
            titleVisibility: .visible,
            presenting: pendingRemoval
        ) { status in
            Button("Remove", role: .destructive) {
                pendingRemoval = nil
                Task { await devices.remove(status.device.id) }
            }
            Button("Cancel", role: .cancel) { pendingRemoval = nil }
        } message: { status in
            Text("This deletes its folders and all chats it owns, including chats moved here, from every device. The \(Self.kind(status.device)) starts again empty.")
        }
    }

    private func connection(_ code: ConnectionCode) -> some View {
        let link = code.link(scheme: Self.linkScheme)
        return HStack(alignment: .center, spacing: 20) {
            ConnectionQRCode(link: link)
            VStack(alignment: .leading, spacing: 8) {
                Text("On the same tailnet, open Settings → Devices on your iPhone or iPad and scan this QR code or paste the link.")
                    .font(.settingsBody)
                    .fixedSize(horizontal: false, vertical: true)
                Button(copiedLink == link ? "Link copied" : "Copy connection link") {
                    NSPasteboard.general.clearContents()
                    if NSPasteboard.general.setString(link.absoluteString, forType: .string) {
                        copiedLink = link
                    }
                }
                .buttonStyle(SettingsQuietButtonStyle())
                Text("Code  \(code.code)   ·   \(code.address)\(code.port == wovenPort ? "" : ":\(code.port)")")
                    .font(.settingsSecondary.monospaced())
                    .foregroundStyle(WovenPalette.mutedForeground)
                    .textSelection(.enabled)
            }
        }
        .padding(.vertical, 6)
    }

    static func kind(_ device: WovenProtocol.Machine) -> String { device.platform == .iPad ? "iPad" : "iPhone" }

    private static func detail(_ status: DeviceStatus) -> String {
        guard let synced = status.lastSyncedAt else { return kind(status.device) + " · Not synced with this Mac yet" }
        return kind(status.device) + " · Synced with this Mac " + min(synced, Date()).formatted(.relative(presentation: .named))
    }

    /// A development build connects the development iPhone and iPad app; a release build the released one.
    private static var linkScheme: String {
        #if DEBUG
        "wovenmatter-dev"
        #else
        "wovenmatter"
        #endif
    }
}

/// The link as a QR code, black on a plain light tile in every theme so it scans.
private struct ConnectionQRCode: View {
    let link: URL

    var body: some View {
        Group {
            if let image = Self.image(link) {
                // Each module is a whole number of points, never smoothed.
                let side = CGFloat(image.width * max(1, 148 / image.width))
                Image(decorative: image, scale: 1)
                    .interpolation(.none)
                    .resizable()
                    .frame(width: side, height: side)
            }
        }
        .padding(12)
        .background(Color.white, in: RoundedRectangle(cornerRadius: WovenMetrics.controlRadius, style: .continuous))
        .accessibilityElement()
        .accessibilityLabel("QR code to connect an iPhone or iPad")
    }

    private static func image(_ link: URL) -> CGImage? {
        guard let filter = CIFilter(name: "CIQRCodeGenerator") else { return nil }
        filter.setValue(Data(link.absoluteString.utf8), forKey: "inputMessage")
        filter.setValue("M", forKey: "inputCorrectionLevel")
        guard let output = filter.outputImage else { return nil }
        return CIContext(options: [.useSoftwareRenderer: true]).createCGImage(output, from: output.extent)
    }
}
