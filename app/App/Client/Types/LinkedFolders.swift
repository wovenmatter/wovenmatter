import Foundation
import WovenProtocol

/// Which of the library's folders are one folder in the sidebar. Each library folder is a
/// directory on one device; a sidebar folder links one or more of them, at most one current
/// directory per device, and names one device its default. Kept in a synced setting.
struct FolderLinks: Codable, Equatable, Sendable {
    static let setting = "mac.folderLinks"

    /// For each sidebar folder, by its first library folder's id, the library folders linked
    /// to it after that one, in the order they were linked. A device's earlier directories
    /// stay linked so their chats stay in the folder.
    var members: [String: [String]] = [:]
    /// For each sidebar folder, the device new chats start on while it is online.
    var defaults: [String: String] = [:]
    /// The library folders chosen as their device's current directory in their folder. A
    /// device with none chosen uses its first.
    var current: Set<String> = []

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
    /// is a folder of its own on its one device. A link whose first folder is gone goes by
    /// the next one still there.
    func folders(from records: [WorkspaceFolderRecord]) -> [LinkedFolder] {
        let byID = Dictionary(records.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var groups: [String: (members: [WorkspaceFolderRecord], defaultMachineID: String?)] = [:]
        var linked = Set<String>()
        for (key, rest) in members.sorted(by: { $0.key < $1.key }) {
            let present = ([key] + rest).compactMap { byID[$0] }.filter { !linked.contains($0.id) }
            guard let first = present.first else { continue }
            linked.formUnion(present.map(\.id))
            groups[first.id] = (present, defaults[key])
        }
        return records.compactMap { record in
            if let group = groups[record.id] {
                return LinkedFolder(anchor: record, members: group.members, defaultMachineID: group.defaultMachineID,
                                    currentIDs: current)
            }
            return linked.contains(record.id) ? nil
                : LinkedFolder(anchor: record, members: [record], defaultMachineID: nil, currentIDs: [])
        }
    }

    /// The key of the link `folderID` is in, if it is in one.
    private func key(of folderID: String) -> String? {
        members[folderID] != nil ? folderID : members.first { $0.value.contains(folderID) }?.key
    }

    /// Links library folder `folderID`, on `machineID`, to the sidebar folder `anchorID` is
    /// in, as the current directory on that device. A folder linked to others brings them
    /// along; on the devices this folder already has, its current directories stay current.
    /// `machines` gives each linked library folder's device.
    mutating func link(_ folderID: String, on machineID: String, to anchorID: String, machines: [String: String]) {
        let target = key(of: anchorID) ?? anchorID
        var group = members[target] ?? []
        if let source = key(of: folderID), source != target {
            let carried = ([source] + (members.removeValue(forKey: source) ?? [])).filter { $0 != folderID }
            if let defaultMachine = defaults.removeValue(forKey: source), defaults[target] == nil {
                defaults[target] = defaultMachine
            }
            let held = Set(([target] + group).compactMap { machines[$0] })
            current.subtract(carried.filter { machines[$0].map(held.contains) == true })
            group += carried
        }
        current.subtract(([target] + group).filter { $0 != folderID && machines[$0] == machineID })
        current.insert(folderID)
        // A directory already linked keeps its place, which orders the devices.
        if folderID != target, !group.contains(folderID) { group.append(folderID) }
        members[target] = group.isEmpty ? nil : group
    }

    /// Makes `machineID` the device new chats in the folder start on while it is online.
    mutating func setDefault(_ machineID: String, for folderID: String) {
        defaults[key(of: folderID) ?? folderID] = machineID
    }

    /// Takes a device's directories out of the folder `folderID` is in, as the links are
    /// now. They become a folder of their own, with their chats, so nothing is lost.
    /// `machines` gives each linked library folder's device; one it lacks stays.
    mutating func unlink(machineID: String, from folderID: String, machines: [String: String]) {
        let key = key(of: folderID) ?? folderID
        let linked = [key] + (members[key] ?? [])
        let leaving = linked.filter { machines[$0] == machineID }
        let staying = linked.filter { machines[$0] != machineID }
        guard let newAnchor = staying.first, let leavingAnchor = leaving.first else { return }
        members.removeValue(forKey: key)
        let defaultMachine = defaults.removeValue(forKey: key)
        if staying.count > 1 { members[newAnchor] = Array(staying.dropFirst()) }
        if let defaultMachine, defaultMachine != machineID { defaults[newAnchor] = defaultMachine }
        if leaving.count > 1 { members[leavingAnchor] = Array(leaving.dropFirst()) }
    }

    /// Forgets library folders that are gone, and folders whose links all went.
    mutating func remove(_ folderIDs: Set<String>) {
        current.subtract(folderIDs)
        for (anchor, linked) in members {
            let rest = linked.filter { !folderIDs.contains($0) }
            if folderIDs.contains(anchor) {
                members.removeValue(forKey: anchor)
                let defaultMachine = defaults.removeValue(forKey: anchor)
                // The next linked folder carries the rest.
                if let first = rest.first, rest.count > 1 {
                    members[first] = Array(rest.dropFirst())
                    defaults[first] = defaultMachine
                }
            } else {
                members[anchor] = rest.isEmpty ? nil : rest
                if rest.isEmpty { defaults.removeValue(forKey: anchor) }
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
    /// The library folders chosen as their device's current directory.
    let currentIDs: Set<String>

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

    /// The directory new chats on `machineID` use: the one chosen there, else its first.
    func current(on machineID: String) -> WorkspaceFolderRecord? {
        let onDevice = members.filter { $0.machineID == machineID }
        return onDevice.last { currentIDs.contains($0.id) } ?? onDevice.first
    }

    /// `record`, one of its directories, under the folder's name, for menus that list folders
    /// by directory.
    func named(_ record: WorkspaceFolderRecord) -> WorkspaceFolderRecord {
        var named = record
        named.name = name
        return named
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

    /// The sidebar name of the folder a library folder is linked to.
    func folderName(_ folderID: String?) -> String? {
        linkedFolder(containing: folderID)?.name ?? workspace.folder(id: folderID)?.name
    }
}
