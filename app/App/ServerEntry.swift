import Foundation
import WovenServerKit

/// The app's own signed program run as this Mac's background server
/// (`--server DATA-FOLDER …`). It runs `WovenServerKit` and nothing of the UI,
/// so the permissions macOS grants Woven Matter cover the server and every
/// process it starts. This is the only file in the app that imports the server.
enum ServerEntry {
    static let argument = "--server"

    /// The key this Mac's server keeps for its window's browser sign-ins,
    /// from the Keychain, which gives it only to this program.
    static func browserWindowKey(machine: String) -> Data? {
        try? KeychainSecretStore(account: machine).read(browserWindowSecret)
    }

    static func run(_ arguments: [String]) -> Never {
        // The harness catalog, Pi Durable and the channels runtime ship inside the
        // app, with the Node that runs them.
        if let resources = Bundle.main.resourcePath {
            // A terminal opened by another instance may inherit its resource path.
            // The web client needs the assets of the bundle that launched it.
            setenv("WOVEN_RESOURCES", resources, arguments.first == "--web" ? 1 : 0)
            setenv("WOVEN_NODE", resources + "/default-agent/bin/node", 0)
        }
        // A launch agent can outlive several app updates.
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "dev"
        Task.detached {
            do {
                // The status `run` returns: a machine another one removed exits
                // with `removedStatus`, and launchd, which restarts the server only
                // after a crash, leaves it stopped.
                exit(try await ServerCommand.run(arguments, bundleVersion: version, installedVersion: installedVersion))
            } catch {
                FileHandle.standardError.write(Data("woven-server: \(error)\n".utf8))
                exit(2)
            }
        }
        dispatchMain()
    }

    /// The release of the app on disk now, which an update replaces under the running server.
    static func installedVersion() -> String? {
        let plist = Bundle.main.bundleURL.appending(path: "Contents/Info.plist")
        guard let data = try? Data(contentsOf: plist),
              let info = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else { return nil }
        return info["CFBundleShortVersionString"] as? String
    }
}
