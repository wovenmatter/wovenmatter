import Foundation
import WovenProtocol

/// Where each of the person's machines answered, kept on the device in the
/// data folder and never in the library or synced: what the device dials.
struct AddressBook: Sendable {
  struct Entry: Codable, Sendable, Hashable {
    var name: String
    var host: String
    var port: Int
    /// The release it last said it runs, once it has been reached.
    var appVersion: String?
  }

  let file: URL
  /// Peers and saved entries must meet the same rule as a direct connection.
  let network: DeviceNetwork
  private(set) var entries: [String: Entry]

  init(file: URL, network: DeviceNetwork = .current) {
    self.file = file
    self.network = network
    let saved = (try? Data(contentsOf: file)).flatMap { try? JSONDecoder().decode([String: Entry].self, from: $0) }
    entries = saved?.filter { network.admits(host: $0.value.host, port: $0.value.port) } ?? [:]
  }

  /// Records where a machine answers; true when that changed anything.
  @discardableResult
  mutating func set(_ machineID: String, _ entry: Entry) -> Bool {
    guard network.admits(host: entry.host, port: entry.port), entries[machineID] != entry else { return false }
    entries[machineID] = entry
    save()
    return true
  }

  mutating func remove(_ machineID: String) {
    guard entries.removeValue(forKey: machineID) != nil else { return }
    save()
  }

  mutating func removeAll() {
    entries.removeAll()
    try? FileManager.default.removeItem(at: file)
  }

  private func save() {
    try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
    try? JSONEncoder().encode(entries).write(to: file, options: .atomic)
  }
}
