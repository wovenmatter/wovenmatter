import Foundation
import WovenProtocol

/// Which of the library's folders are one folder in the sidebar. Each library folder is a
/// directory on one device; a sidebar folder links one or more of them, at most one current
/// directory per device, and names one device its default. Kept in a synced setting.
struct FolderLinks: Codable, Equatable, Sendable {
    static let setting = "mac.folderLinks"

    /// For each sidebar folder, by its first library folder's id, the library folders linked
    /// to it after that one, in the order they were linked. A device's last one is current;
    /// earlier ones on that device stay linked so their chats stay in the folder.
    var members: [String: [String]] = [:]
    /// For each sidebar folder, the device new chats start on while it is online.
    var defaults: [String: String] = [:]

    init() {}

    init(_ value: JSONValue?) {
        guard case .string(let raw) = value, let data = raw.data(using: .utf8),
              let links = try? JSONDecoder().decode(FolderLinks.self, from: data) else { return }
        self = links
    }

    var value: JSONValue {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        guard let data = try? encoder.encode(self), let raw = String(data: data, encoding: .utf8) else { return .null }
        return .string(raw)
    }

    /// The sidebar's folders, built from the library's. A library folder linked to no other
    /// is a folder of its own on its one device.
    func folders(from records: [WorkspaceFolderRecord]) -> [LinkedFolder] {
        let byID = Dictionary(records.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let linked = Set(members.values.joined())
        return records.filter { !linked.contains($0.id) }.map { anchor in
            let rest = (members[anchor.id] ?? []).compactMap { byID[$0] }
            return LinkedFolder(anchor: anchor, members: [anchor] + rest, defaultMachineID: defaults[anchor.id])
        }
    }

    mutating func link(_ folderID: String, to anchorID: String) {
        // A folder that had others linked to it brings them along.
        let carried = members.removeValue(forKey: folderID) ?? []
        if let defaultMachine = defaults.removeValue(forKey: folderID), defaults[anchorID] == nil {
            defaults[anchorID] = defaultMachine
        }
        members[anchorID, default: []].append(contentsOf: [folderID] + carried)
    }

    /// Takes a device's directories out of a folder. They become a folder of their own,
    /// with their chats, so nothing is lost.
    mutating func unlink(machineID: String, from folder: LinkedFolder) {
        let leaving = folder.members.filter { $0.machineID == machineID }.map(\.id)
        let staying = folder.members.filter { $0.machineID != machineID }.map(\.id)
        guard let newAnchor = staying.first, let leavingAnchor = leaving.first else { return }
        members.removeValue(forKey: folder.id)
        let defaultMachine = defaults.removeValue(forKey: folder.id)
        if staying.count > 1 { members[newAnchor] = Array(staying.dropFirst()) }
        if let defaultMachine, defaultMachine != machineID { defaults[newAnchor] = defaultMachine }
        if leaving.count > 1 { members[leavingAnchor] = Array(leaving.dropFirst()) }
    }

    /// Forgets library folders that are gone, and folders whose links all went.
    mutating func remove(_ folderIDs: Set<String>) {
        for (anchor, linked) in members {
            if folderIDs.contains(anchor) {
                members.removeValue(forKey: anchor)
                defaults.removeValue(forKey: anchor)
                // The next linked folder carries the rest.
                let rest = linked.filter { !folderIDs.contains($0) }
                if let first = rest.first, rest.count > 1 { members[first] = Array(rest.dropFirst()) }
            } else {
                let rest = linked.filter { !folderIDs.contains($0) }
                members[anchor] = rest.isEmpty ? nil : rest
            }
        }
    }
}

/// A folder as the sidebar shows it: one name, linked to a directory on each of its devices.
/// Its id, name, pin and place are its first library folder's.
struct LinkedFolder: Identifiable, Hashable, Sendable {
    let anchor: WorkspaceFolderRecord
    /// Every linked library folder, the first first.
    let members: [WorkspaceFolderRecord]
    let defaultMachineID: String?

    var id: String { anchor.id }
    var name: String { anchor.name }
    var isPinned: Bool { anchor.isPinned }
    var position: Int { anchor.position }
    var memberIDs: Set<String> { Set(members.map(\.id)) }

    /// The devices, in the order they were linked, each once.
    var machineIDs: [String] {
        var seen = Set<String>()
        return members.map(\.machineID).filter { seen.insert($0).inserted }
    }

    /// The directory new chats on `machineID` use: the one linked there last.
    func current(on machineID: String) -> WorkspaceFolderRecord? {
        members.last { $0.machineID == machineID }
    }

    /// The default device when it is online, else the first online one, else the default.
    func preferredMachineID(online: Set<String>) -> String? {
        let ordered = machineIDs
        let defaultID = defaultMachineID.flatMap { ordered.contains($0) ? $0 : nil } ?? ordered.first
        if let defaultID, online.contains(defaultID) { return defaultID }
        return ordered.first { online.contains($0) } ?? defaultID
    }

    var defaultMachine: String? {
        defaultMachineID.flatMap { machineIDs.contains($0) ? $0 : nil } ?? machineIDs.first
    }

    static func ordered(_ folders: [LinkedFolder]) -> (pinned: [LinkedFolder], unpinned: [LinkedFolder]) {
        let sorted = folders.sorted {
            if $0.position != $1.position { return $0.position < $1.position }
            let names = $0.name.localizedCaseInsensitiveCompare($1.name)
            if names != .orderedSame { return names == .orderedAscending }
            return $0.id < $1.id
        }
        return (sorted.filter(\.isPinned), sorted.filter { !$0.isPinned })
    }
}

extension ApplicationModel {
    /// The sidebar's folders.
    var linkedFolders: [LinkedFolder] {
        settings.folderLinks.folders(from: workspace.workspaceOverview?.folders ?? [])
    }

    /// The folder a library folder is linked to.
    func linkedFolder(containing folderID: String?) -> LinkedFolder? {
        guard let folderID else { return nil }
        return linkedFolders.first { $0.memberIDs.contains(folderID) }
    }
}
