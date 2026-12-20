import WovenProtocol
#if os(macOS)
import AppKit
typealias ShareController = NSViewController
#else
import UIKit
typealias ShareController = UIViewController
#endif

/// No compose step and no network access. Complete the share only after
/// the file is in the shared container.
@MainActor
final class ShareViewController: ShareController {
    private var started = false

    #if os(macOS)
    private let status = NSTextField(labelWithString: "Saving to Vault…")
    override func loadView() {
        view = NSView(frame: NSRect(x: 0, y: 0, width: 320, height: 100))
        status.maximumNumberOfLines = 3
        positionStatus()
    }
    override func viewDidAppear() {
        super.viewDidAppear()
        save()
    }
    #else
    private let status = UILabel()
    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground
        status.text = "Saving to Vault…"
        status.numberOfLines = 0
        positionStatus()
    }
    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        save()
    }
    #endif

    private func positionStatus() {
        view.addSubview(status)
        #if os(macOS)
        status.alignment = .center
        #else
        status.textAlignment = .center
        #endif
        status.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            status.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 16),
            status.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -16),
            status.centerYAnchor.constraint(equalTo: view.centerYAnchor)
        ])
    }

    private func save() {
        guard !started, let context = extensionContext else { return }
        started = true
        Task {
            do {
                let items = context.inputItems.compactMap { $0 as? NSExtensionItem }
                guard let link = await Self.capture(items) else {
                    throw CocoaError(.fileReadUnsupportedScheme)
                }
                try VaultInbox().enqueue(link)
                context.completeRequest(returningItems: nil)
            } catch {
                let message = (error as? CocoaError)?.code == .fileReadUnsupportedScheme
                    ? "Share a web link to save it in Vault." : "Couldn’t save to Vault. \(error.localizedDescription)"
                #if os(macOS)
                status.stringValue = message
                #else
                status.text = message
                #endif
                try? await Task.sleep(for: .seconds(2))
                context.cancelRequest(withError: error)
            }
        }
    }

    static func capture(_ items: [NSExtensionItem]) async -> SaveToVault? {
        let providers = items.flatMap { $0.attachments ?? [] }
        let address = await first(NSURL.self, in: providers)
        let title = items.compactMap { $0.attributedTitle?.string }.first
            ?? providers.first(where: { $0.canLoadObject(ofClass: NSURL.self) })?.suggestedName
        let text = await first(NSString.self, in: providers, excluding: address)
        let caption = text ?? items.compactMap { $0.attributedContentText?.string }.first ?? ""
        return VaultInbox.capture(address: address, title: title, text: caption)
    }

    private static func first(_ type: NSItemProviderReading.Type, in providers: [NSItemProvider],
                              excluding duplicate: String? = nil) async -> String? {
        for provider in providers where provider.canLoadObject(ofClass: type) {
            let value: String? = await withCheckedContinuation { continuation in
                provider.loadObject(ofClass: type) { item, _ in
                    continuation.resume(returning: (item as? URL)?.absoluteString ?? (item as? String))
                }
            }
            if let value, !value.isEmpty, value != duplicate { return value }
        }
        return nil
    }
}
