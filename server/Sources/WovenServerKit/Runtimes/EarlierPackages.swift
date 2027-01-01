import Foundation

/// The packages earlier releases downloaded into the data folder: an ACP adapter
/// for each CLI (`harnesses/`) and Pi Durable's SDK updates (`pi-durable/sdk`).
/// Both ship with the server now and nothing reads these, whatever their
/// version, so the server removes them as it starts.
enum EarlierPackages {
  /// Before any runtime starts here. A process that an earlier server left
  /// running may still load a file of these, so while there is one, or the
  /// processes cannot be listed, they stay for the next start.
  static func remove(from dataFolder: URL, processes: () -> [String]? = { processCommands()?.map(\.command) }) {
    let manager = FileManager.default
    let harnesses = dataFolder.appendingPathComponent("harnesses", isDirectory: true)
    let sdk = dataFolder.appendingPathComponent("pi-durable/sdk", isDirectory: true)
    guard manager.fileExists(atPath: harnesses.path) || manager.fileExists(atPath: sdk.path) else { return }
    guard let running = processes(), !running.contains(where: { uses($0, dataFolder: dataFolder) }) else { return }
    try? manager.removeItem(at: sdk)
    // Only what the adapter installs made: the generations, and the links into them.
    let installations = harnesses.appendingPathComponent("Installations", isDirectory: true)
    let bin = harnesses.appendingPathComponent("bin", isDirectory: true)
    for name in (try? manager.contentsOfDirectory(atPath: bin.path)) ?? [] {
      let link = bin.appendingPathComponent(name).path
      guard let target = try? manager.destinationOfSymbolicLink(atPath: link), target.contains("/Installations/adapter-") else { continue }
      try? manager.removeItem(atPath: link)
    }
    for name in (try? manager.contentsOfDirectory(atPath: installations.path)) ?? [] where name.hasPrefix("adapter-") {
      try? manager.removeItem(at: installations.appendingPathComponent(name))
    }
    for folder in [bin, installations, harnesses] where (try? manager.contentsOfDirectory(atPath: folder.path))?.isEmpty == true {
      try? manager.removeItem(at: folder)
    }
  }

  /// An adapter runs by its path in the data folder and the channels runtime
  /// names its config there. A Pi Durable chat names neither, so any one
  /// counts, another instance's too.
  private static func uses(_ command: String, dataFolder: URL) -> Bool {
    command.contains(dataFolder.appendingPathComponent("harnesses").path + "/")
      || command.hasSuffix(" --config " + dataFolder.appendingPathComponent("channels-runtime/config.json").path)
      || command.contains("/default-agent/src/main.mjs")
  }
}
